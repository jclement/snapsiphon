// faultproxy sits between SnapSiphon and a real S3 server and breaks requests
// on purpose, the way networks, proxies and providers do.
//
// It terminates HTTPS with its own certificate, forwards each request to the
// upstream server over HTTPS, and keeps the client's Host header so SigV4
// signatures still verify. With no rules it passes everything through.
//
// Tests script it over the same listener, under /_proxy/ (an invalid bucket
// name, so it can't collide with S3 paths):
//
//	PUT    /_proxy/rules   replace the rules with a JSON list (see Rule)
//	DELETE /_proxy/rules   remove every rule
//	GET    /_proxy/log     every request seen since the last clear, as JSON
//	DELETE /_proxy/log     clear the log
//
// HTTP/2 is turned off so a connection can be cut mid-request.
package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Rule says which requests to break and how. Empty match fields match
// anything.
type Rule struct {
	// Op is the S3 operation: create, part, complete, abort, listparts,
	// listuploads, put, get, head, list, delete, batchdelete.
	Op     string `json:"op,omitempty"`
	Method string `json:"method,omitempty"`
	// Part matches one part number of an UploadPart.
	Part int `json:"part,omitempty"`
	// Key matches when the request path contains it.
	Key string `json:"key,omitempty"`
	// MinBytes matches requests whose declared body is at least this large.
	MinBytes int64 `json:"minBytes,omitempty"`

	// Skip lets this many matching requests through before the rule acts.
	Skip int `json:"skip,omitempty"`
	// Times is how many requests the rule acts on; 0 means every one.
	Times int `json:"times,omitempty"`

	// Action is one of:
	//   status     answer Status with an S3 error Code, without forwarding
	//              (with Forward, after the server has handled the request)
	//   drop       forward, but cut the connection after AfterBytes of body
	//   lose_reply forward the whole request, then cut the connection
	//              instead of passing the server's reply on
	//   hang       hold the request for Seconds (or until the client gives
	//              up), then cut the connection; forwards first with Forward
	//   reset      cut the connection at once, sending a TCP reset
	//   delay      wait Seconds, then forward normally
	//   slow       forward, feeding the body at BytesPerSec
	Action      string  `json:"action"`
	Status      int     `json:"status,omitempty"`
	Code        string  `json:"code,omitempty"`
	Forward     bool    `json:"forward,omitempty"`
	AfterBytes  int64   `json:"afterBytes,omitempty"`
	Seconds     float64 `json:"seconds,omitempty"`
	BytesPerSec int64   `json:"bytesPerSec,omitempty"`

	seen, acted int
}

// Entry is one request in the log.
type Entry struct {
	Seq      int    `json:"seq"`
	Op       string `json:"op"`
	Method   string `json:"method"`
	Path     string `json:"path"`
	Query    string `json:"query"`
	Part     int    `json:"part,omitempty"`
	Bytes    int64  `json:"bytes"`
	Action   string `json:"action,omitempty"`
	Upstream int    `json:"upstream,omitempty"` // the server's status, if it answered
	Status   int    `json:"status,omitempty"`   // what the client got; 0 if cut
	Millis   int64  `json:"ms"`
}

type proxy struct {
	upstream *url.URL
	client   *http.Client

	mu    sync.Mutex
	rules []*Rule
	log   []Entry
	seq   int
}

func classify(r *http.Request) (string, int) {
	q := r.URL.Query()
	part, _ := strconv.Atoi(q.Get("partNumber"))
	// Path style: /bucket or /bucket/key...
	segments := strings.SplitN(strings.TrimPrefix(r.URL.Path, "/"), "/", 2)
	hasKey := len(segments) == 2 && segments[1] != ""
	switch r.Method {
	case http.MethodPost:
		switch {
		case q.Has("uploads"):
			return "create", 0
		case q.Has("uploadId"):
			return "complete", 0
		case q.Has("delete"):
			return "batchdelete", 0
		}
	case http.MethodPut:
		if q.Has("uploadId") {
			return "part", part
		}
		return "put", 0
	case http.MethodDelete:
		if q.Has("uploadId") {
			return "abort", 0
		}
		return "delete", 0
	case http.MethodHead:
		return "head", 0
	case http.MethodGet:
		switch {
		case q.Has("uploadId"):
			return "listparts", 0
		case q.Has("uploads"):
			return "listuploads", 0
		case !hasKey:
			return "list", 0
		}
		return "get", 0
	}
	return strings.ToLower(r.Method), 0
}

// match picks the rule for a request and counts it, under the lock.
func (p *proxy) match(op string, part int, r *http.Request) *Rule {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, rule := range p.rules {
		if rule.Op != "" && rule.Op != op ||
			rule.Method != "" && !strings.EqualFold(rule.Method, r.Method) ||
			rule.Part != 0 && rule.Part != part ||
			rule.Key != "" && !strings.Contains(r.URL.Path, rule.Key) ||
			rule.MinBytes != 0 && r.ContentLength < rule.MinBytes {
			continue
		}
		if rule.Times != 0 && rule.acted >= rule.Times {
			continue
		}
		rule.seen++
		if rule.seen <= rule.Skip {
			return nil
		}
		rule.acted++
		copy := *rule
		return &copy
	}
	return nil
}

func (p *proxy) record(e Entry) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.seq++
	e.Seq = p.seq
	p.log = append(p.log, e)
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if strings.HasPrefix(r.URL.Path, "/_proxy/") {
		p.control(w, r)
		return
	}
	start := time.Now()
	op, part := classify(r)
	rule := p.match(op, part, r)
	entry := Entry{Op: op, Method: r.Method, Path: r.URL.Path, Query: r.URL.RawQuery, Part: part,
		Bytes: r.ContentLength}
	if rule != nil {
		entry.Action = rule.Action
	}
	defer func() {
		entry.Millis = time.Since(start).Milliseconds()
		p.record(entry)
	}()

	if rule == nil {
		entry.Upstream, entry.Status = p.forward(w, r, r.Body)
		return
	}
	switch rule.Action {
	case "status":
		if rule.Forward {
			status, _, _, err := p.roundTrip(r, r.Body)
			if err == nil {
				entry.Upstream = status
			}
		} else {
			drainSmall(r)
		}
		writeS3Error(w, rule.Status, rule.Code)
		entry.Status = rule.Status
	case "drop":
		body := &cutReader{r: r.Body, left: rule.AfterBytes}
		status, _, _, err := p.roundTrip(r, body)
		if err == nil {
			entry.Upstream = status
		}
		cut(w)
	case "lose_reply":
		status, _, _, err := p.roundTrip(r, r.Body)
		if err == nil {
			entry.Upstream = status
		}
		cut(w)
	case "hang":
		if rule.Forward {
			status, _, _, err := p.roundTrip(r, r.Body)
			if err == nil {
				entry.Upstream = status
			}
		} else {
			drainSmall(r)
		}
		wait := time.Duration(rule.Seconds * float64(time.Second))
		if wait <= 0 {
			wait = time.Hour
		}
		select {
		case <-time.After(wait):
		case <-r.Context().Done():
		}
		cut(w)
	case "reset":
		cut(w)
	case "delay":
		select {
		case <-time.After(time.Duration(rule.Seconds * float64(time.Second))):
		case <-r.Context().Done():
			cut(w)
			return
		}
		entry.Upstream, entry.Status = p.forward(w, r, r.Body)
	case "slow":
		body := &slowReader{r: r.Body, rate: rule.BytesPerSec, start: time.Now()}
		entry.Upstream, entry.Status = p.forward(w, r, body)
	default:
		writeS3Error(w, 500, "UnknownProxyAction")
		entry.Status = 500
	}
}

// roundTrip sends the request upstream and reads the whole reply.
func (p *proxy) roundTrip(r *http.Request, body io.Reader) (int, http.Header, []byte, error) {
	resp, err := p.send(r, body)
	if err != nil {
		return 0, nil, nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	return resp.StatusCode, resp.Header, data, err
}

func (p *proxy) send(r *http.Request, body io.Reader) (*http.Response, error) {
	target := *p.upstream
	target.Path = r.URL.Path
	target.RawPath = r.URL.RawPath
	target.RawQuery = r.URL.RawQuery
	var out io.Reader = body
	if r.ContentLength == 0 {
		out = http.NoBody
	}
	req, err := http.NewRequestWithContext(r.Context(), r.Method, target.String(), out)
	if err != nil {
		return nil, err
	}
	for k, v := range r.Header {
		switch strings.ToLower(k) {
		case "connection", "proxy-connection", "keep-alive", "te", "trailer", "upgrade":
			continue
		}
		req.Header[k] = v
	}
	req.Host = r.Host // signed by SigV4
	req.ContentLength = r.ContentLength
	if len(r.TransferEncoding) > 0 {
		req.TransferEncoding = r.TransferEncoding
	}
	return p.client.Do(req)
}

// forward passes the reply back as it arrives.
func (p *proxy) forward(w http.ResponseWriter, r *http.Request, body io.Reader) (upstream, status int) {
	resp, err := p.send(r, body)
	if err != nil {
		if r.Context().Err() != nil {
			return 0, 0
		}
		writeS3Error(w, http.StatusBadGateway, "ProxyUpstreamError")
		return 0, http.StatusBadGateway
	}
	defer resp.Body.Close()
	for k, v := range resp.Header {
		w.Header()[k] = v
	}
	w.WriteHeader(resp.StatusCode)
	buf := make([]byte, 256<<10)
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := w.Write(buf[:n]); werr != nil {
				break
			}
		}
		if err != nil {
			break
		}
	}
	return resp.StatusCode, resp.StatusCode
}

// drainSmall reads a small body, as a server would before answering, and
// leaves a large one unread, as a proxy refusing it would.
func drainSmall(r *http.Request) {
	if r.ContentLength >= 0 && r.ContentLength <= 1<<20 {
		io.Copy(io.Discard, r.Body)
	}
}

func writeS3Error(w http.ResponseWriter, status int, code string) {
	if code == "" {
		code = http.StatusText(status)
	}
	if status >= 400 && status != 413 {
		w.Header().Set("Content-Type", "application/xml")
	}
	w.Header().Set("Connection", "close")
	w.WriteHeader(status)
	fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>%s</Code><Message>injected by faultproxy</Message></Error>`, code)
}

// cut closes the client's connection without a reply, with a TCP reset.
func cut(w http.ResponseWriter) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		panic(http.ErrAbortHandler)
	}
	conn, _, err := hj.Hijack()
	if err != nil {
		return
	}
	if tlsConn, ok := conn.(*tls.Conn); ok {
		if tcp, ok := tlsConn.NetConn().(*net.TCPConn); ok {
			tcp.SetLinger(0)
		}
	}
	conn.Close()
}

var errCut = errors.New("faultproxy: connection cut")

type cutReader struct {
	r    io.Reader
	left int64
}

func (c *cutReader) Read(b []byte) (int, error) {
	if c.left <= 0 {
		return 0, errCut
	}
	if int64(len(b)) > c.left {
		b = b[:c.left]
	}
	n, err := c.r.Read(b)
	c.left -= int64(n)
	return n, err
}

type slowReader struct {
	r     io.Reader
	rate  int64
	start time.Time
	sent  int64
}

func (s *slowReader) Read(b []byte) (int, error) {
	if s.rate > 0 {
		if len(b) > int(s.rate/10)+1 {
			b = b[:s.rate/10+1]
		}
		due := s.start.Add(time.Duration(float64(s.sent) / float64(s.rate) * float64(time.Second)))
		if wait := time.Until(due); wait > 0 {
			time.Sleep(wait)
		}
	}
	n, err := s.r.Read(b)
	s.sent += int64(n)
	return n, err
}

func (p *proxy) control(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	switch {
	case r.URL.Path == "/_proxy/rules" && r.Method == http.MethodPut:
		var rules []*Rule
		if err := json.NewDecoder(r.Body).Decode(&rules); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		for _, rule := range rules {
			switch rule.Action {
			case "status", "drop", "lose_reply", "hang", "reset", "delay", "slow":
			default:
				http.Error(w, "unknown action "+rule.Action, http.StatusBadRequest)
				return
			}
		}
		p.mu.Lock()
		p.rules = rules
		p.mu.Unlock()
		w.Write([]byte("{}"))
	case r.URL.Path == "/_proxy/rules" && r.Method == http.MethodDelete:
		p.mu.Lock()
		p.rules = nil
		p.mu.Unlock()
		w.Write([]byte("{}"))
	case r.URL.Path == "/_proxy/log" && r.Method == http.MethodGet:
		p.mu.Lock()
		data, _ := json.Marshal(append([]Entry{}, p.log...))
		p.mu.Unlock()
		w.Write(data)
	case r.URL.Path == "/_proxy/log" && r.Method == http.MethodDelete:
		p.mu.Lock()
		p.log = nil
		p.mu.Unlock()
		w.Write([]byte("{}"))
	default:
		http.NotFound(w, r)
	}
}

func main() {
	listen := flag.String("listen", "127.0.0.1:0", "address to listen on")
	upstream := flag.String("upstream", "", "the S3 server, e.g. https://127.0.0.1:9000")
	certFile := flag.String("cert", "", "TLS certificate")
	keyFile := flag.String("key", "", "TLS key")
	caFile := flag.String("ca", "", "CA that signed the upstream's certificate")
	portFile := flag.String("port-file", "", "write the port listened on here")
	flag.Parse()

	up, err := url.Parse(*upstream)
	if err != nil || up.Scheme != "https" {
		log.Fatalf("--upstream must be an https URL: %q", *upstream)
	}
	caPEM, err := os.ReadFile(*caFile)
	if err != nil {
		log.Fatal(err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		log.Fatal("no certificate in --ca")
	}
	cert, err := tls.LoadX509KeyPair(*certFile, *keyFile)
	if err != nil {
		log.Fatal(err)
	}
	transport := &http.Transport{
		TLSClientConfig:     &tls.Config{RootCAs: pool},
		DisableCompression:  true,
		MaxIdleConnsPerHost: 32,
		IdleConnTimeout:     30 * time.Second,
		TLSNextProto:        map[string]func(string, *tls.Conn) http.RoundTripper{},
	}
	p := &proxy{upstream: up, client: &http.Client{
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	if *portFile != "" {
		if err := os.WriteFile(*portFile, []byte(strconv.Itoa(port)), 0o644); err != nil {
			log.Fatal(err)
		}
	}
	srv := &http.Server{
		Handler:      p,
		TLSConfig:    &tls.Config{Certificates: []tls.Certificate{cert}, NextProtos: []string{"http/1.1"}},
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){},
		ErrorLog:     log.New(io.Discard, "", 0),
	}
	log.Printf("faultproxy on 127.0.0.1:%d -> %s", port, up)
	log.Fatal(srv.Serve(tlsListener(ln, srv.TLSConfig)))
}

func tlsListener(ln net.Listener, config *tls.Config) net.Listener {
	return tls.NewListener(ln, config)
}
