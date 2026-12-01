# Encryption decision for Jeff

**This isn't legal advice.** It's a reading of public sources on 2026-11-30, to help you decide or brief an export lawyer. Nothing has been sent, and neither `Info.plist` nor the CSV has been changed.

## Recommendation

1. **Keep `ITSAppUsesNonExemptEncryption` set to `false`**, as long as App Store Connect's questions say no documents are needed **and the app isn't available in France**. Here, `false` means Apple doesn't need encryption documents. It **doesn't** mean the app has no encryption or is outside US export rules. If Apple's answer is different, stop and follow its instructions. Don't choose answers just to get past validation.
2. **Keep the app out of the EU, including France**, as you decided in July. If you want to offer it in France, sort out the French declaration first.
3. **Use mass-market 5D992 as the main US position**, once you or a lawyer has confirmed the app qualifies. Treat the public source code as a possible second reason, not the only one.
4. **Get an answer on the annual report before February 1, 2027.** The current rule doesn't appear to require one for a complete mass-market app, but our notes say it does. Ask BIS or a lawyer. If it's still unclear by mid-January, get advice on whether to file anyway. Don't send the current CSV or email: [both have problems](#problems-in-our-current-notes).

## What we know

- The app encrypts users' files itself, using the age format. It isn't limited to HTTPS or sign-in.
- X25519, P-256, ChaCha20-Poly1305, HKDF and HMAC come from Apple's CryptoKit. Our code puts them together into the age format (`Age.swift`). The app doesn't include a third-party crypto library.
- The source is public on [GitHub](https://github.com/jclement/snapsiphon) under the MIT licence.
- Commit `56deff0` changed the flag from `true` to `false` on 2026-07-23. Its message says `true` needed a compliance code that the app didn't have or need. Passing validation doesn't prove that `false` is the right answer.
- Our [export notes](../export-compliance/README.md) still say the app isn't exempt and the flag is `true`. They also say the app won't be offered in the EU.

## What Apple says

- `NO` means the app uses no encryption, or only forms that are "exempt from export compliance documentation requirements". Otherwise, use `YES`. Apple says encryption built into the operating system is "typically" exempt. ([Apple: complying with encryption export regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations))
- With `YES`, you "typically" also add the code Apple gives you after it approves your documents. ([Apple: flag](https://developer.apple.com/documentation/bundleresources/information-property-list/itsappusesnonexemptencryption), [Apple: code](https://developer.apple.com/documentation/bundleresources/information-property-list/itsencryptionexportcompliancecode))
- An app using exempt encryption "might alternatively" still need to file a year-end report. Apple says the report isn't needed if you use non-exempt encryption and give Apple documents. That's Apple's summary. The US rules decide what you must file.
- You're responsible for getting the classification and any exemption right. Apple lists "Secure Storage" as one of the main types of app controlled in France. ([Apple: overview](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance))

Apple's [documents table](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption) says:

| Encryption | Documents Apple needs |
|---|---|
| Only what's built into Apple's operating system | None |
| Industry-standard algorithms not provided by Apple's operating system | French declaration, only if the app is available in France |
| Proprietary algorithms not accepted by international standards bodies | US CCATS, plus the French declaration if the app is available in France |

**My reading:** the first two rows both lead to no documents if the app isn't available in France. The algorithms come from Apple, but our code implements the age format, so the first row isn't certain. The third row doesn't seem to fit, because the algorithms are standard. But the table doesn't say how to treat a published format like age that's built from standard algorithms. Answer Apple's questions accurately, and ask Apple if none of the options fit.

## What each answer commits you to

| Answer | What you're telling Apple | What you need to do |
|---|---|---|
| **`false`** | Any encryption is exempt from Apple's document requirements | Keep a record of why, stay out of France unless this is reviewed, and follow any US rules separately. Check again if the encryption or countries change |
| **`true`** | The app uses encryption that isn't exempt | Give Apple any documents it asks for, then normally add its code to `Info.plist`. This can delay release. Don't make up a code or request a CCATS just to fill the gap |
| **No flag** | Nothing in advance | Answer Apple's questions for every upload. This doesn't change your legal duties |

The flag doesn't classify the app under US rules, and it doesn't file anything with BIS.

## US rules

These sections come from the [eCFR](https://www.ecfr.gov/current/title-15/subtitle-B/chapter-VII/subchapter-C), current to 2026-11-25. I read the §772.1 definition on [Cornell's copy](https://www.law.cornell.edu/cfr/text/15/772.1).

### Option 1: mass market (5D992)

[§740.17(b)(1)](https://www.ecfr.gov/current/title-15/section-740.17) says qualifying items that meet the mass-market note are classified as 5A992 or 5D992 after self-classification or classification by BIS. That removes the "EI" and "NS" controls, but not every US export rule. Sanctions and restrictions on certain users, uses and destinations still need checking.

A general-purpose App Store app looks like a plausible fit. **I haven't checked it against every part of Note 3 (the mass-market note), or ruled out every item in §740.17(b)(2) and (b)(3).** That still needs doing, and the reasons need recording, before relying on this.

### Option 2: public source code

- [§742.15(b)](https://www.ecfr.gov/current/title-15/section-742.15) says publicly available 5D002 encryption source code isn't subject to these rules (the EAR), as long as any required notice has been sent. The notice now applies only to "non-standard cryptography".
- [§734.17(b)(2)](https://www.ecfr.gov/current/title-15/section-734.17) treats the "corresponding object code" the same way if the source qualifies. [§734.7(b)](https://www.ecfr.gov/current/title-15/section-734.7) applies that to published 5D002 software only when the **object code is publicly available** and its source meets §742.15(b).
- §772.1 defines non-standard cryptography as proprietary or unpublished cryptographic functionality. That includes algorithms or protocols that haven't been approved by a recognized standards body **and** "have not otherwise been published". age has a [published specification](https://c2sp.org/age), so it appears to fall outside that definition even without approval from a standards body. If so, **no notice is needed**. Confirm this covers every part of our code, including the hardware-key format.

**Why this shouldn't be the only reason:** Apple distributes the app under its own terms. A free download doesn't settle whether that exact app is "publicly available", or whether it's the "corresponding" object code. The source must also match the version you ship. The release script uploads the build before it pushes the code and tag, so the matching source may not be public yet. If you rely on this option, get advice, publish the exact source first and keep it public. Private changes would weaken this argument. Not needing a notice doesn't prove that the App Store version is outside the EAR.

### Annual report

**Our notes appear to be out of date.** [§740.17(e)(3)](https://www.ecfr.gov/current/title-15/section-740.17) limits the mass-market report to components and "executable software". It defines that software as coming "from an existing hardware component", and says it doesn't include "complete binary images of the 'software' running on an end item". SnapSiphon is a complete app, not software from a hardware component.

BIS's [March 29, 2021 rule](https://www.federalregister.gov/documents/2021/03/29/2021-05481/export-administration-regulations-implementation-of-wassenaar-arrangement-2019-plenary-decisions) says mass-market items under (b)(1) "no longer require classification by BIS or submission of a self-classification report except as noted above". The exceptions are those components and their executable software.

| If the app is... | Annual report |
|---|---|
| A complete mass-market app that qualifies under (b)(1) | Doesn't appear to be required. Confirm this |
| Not mass market, but self-classified under (b)(1) as 5D002 | Required |
| Covered by (b)(2) or (b)(3) | This report doesn't apply. Other classification or reporting rules may, so get advice before release |
| Confirmed to be outside the EAR because its source is public | The EAR report wouldn't apply, but see the uncertainty above |

If a report is required, BIS and the ENC Encryption Request Coordinator must **receive** it by February 1. It covers exports from the previous calendar year, and each product is reported once. If you have no new products to report in a later year, you still have to email them to say nothing has changed. The CSV goes to **`crypt-supp8@bis.doc.gov`** and **`enc@nsa.gov`**, with the subject **`self-classification report`**. The email must also give the period covered and a contact person.

**2026 may already count.** The repository has release tags from July 2026, and its README says the app is on TestFlight. Check who got it, where they were and when, then include TestFlight in your question about the **February 1, 2027** deadline. Don't assume only the App Store launch counts.

### Suggested question for BIS or a lawyer

> Our free iOS app encrypts users' files using the published age format and Apple's CryptoKit. Its source code is public under the MIT licence. It has no paid features. Does it qualify as mass-market 5D992.c under §740.17(b)(1)? If so, is the complete app excluded from the annual report under §740.17(e)(3)? Is the version distributed by Apple also "corresponding object code" that is publicly available under §§734.7 and 734.17? Does our 2026 TestFlight distribution affect these answers or any reporting deadline?

## France and the EU

- **France:** a secure storage app may need a declaration there, even if Apple's flag is `false`. France's rules are separate from US rules. Its cybersecurity agency (ANSSI) and the official French law site both blocked automated access, so **I haven't read the French rules, deadlines or exemptions**. Check with ANSSI or a French lawyer before offering the app in France. Don't assume public code or Apple's algorithms make it exempt.
- **The rest of the EU:** Apple's table only requires the French form for France, so leaving out the whole EU isn't needed to avoid that form. Your July decision also avoids publishing trader contact details. [Trader rules](https://developer.apple.com/help/app-store-connect/manage-compliance-information/manage-european-union-digital-services-act-trader-requirements/) are separate from encryption rules. A summary of Apple's page says you may still need to declare your status even if you don't sell in the EU, so check what your account asks for. I haven't reviewed EU export rules.
- **Before submitting:** check the country list in App Store Connect, including whether new countries are added automatically. Check where TestFlight is available too. I haven't seen your account, so I can't confirm that the July decision was put in place.
- **Canada:** you're based there, but I haven't reviewed Canadian export rules. Include them when you ask for advice.

## Problems in our current notes

I haven't changed your decision, and the [notes](../export-compliance/README.md) now link here. These points still need your attention:

| Our notes or CSV | What the sources say |
|---|---|
| The flag is `true` | It has been `false` since `56deff0` |
| "Not exempt" because the app encrypts user data | Apple's form is about which documents it needs. The table appears to require none outside France. Check the live questions |
| Every mass-market app needs an annual report | The current rule and BIS's 2021 explanation appear to exclude complete mass-market apps |
| The report is only needed when something changes, or can simply be sent each year | If the reporting rule applies, a year with no new products needs a "nothing has changed" email. Products are reported once, not every year |
| Send to `crypt@bis.doc.gov`, with a custom subject | §740.17(e)(3) says `crypt-supp8@bis.doc.gov`, with the subject `self-classification report`. The first address is still used for other filings, including public source code notices |
| CSV ECCN is `5D992.c` | The choices in [Supplement No. 8](https://www.law.cornell.edu/cfr/text/15/appendix-Supplement_No_8_to_part_742) (Cornell's copy) include `5D992`, but not `5D992.c` |
| CSV address has commas inside quotes | Supplement No. 8 allows commas only between fields, even though most CSV software accepts quoted commas |
| CSV manufacturing location is `Canada` | It asks for the city and country |
| CSV has `XXX` and address placeholders | These have been left for Jeff. Don't send the file as it is |

## Jeff's decisions

- [ ] Confirm the classification and whether a report is needed. Record who answered, the date and the reason.
- [ ] Check TestFlight's 2026 dates and countries before February 1, 2027.
- [ ] Confirm the App Store countries, especially that France is excluded, and your EU trader status.
- [ ] Answer App Store Connect's questions accurately, and save the questions, answers and result.
- [ ] Choose `false`, or follow Apple's document steps for `true`. Make sure the uploaded build matches.
- [ ] Update the export notes to match your decision. Fix the CSV only if it's needed.
- [ ] Review this again if the encryption, licence, public source, app type or countries change.
