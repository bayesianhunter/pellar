# Design a store page with the owner

Use this before [custom pages](custom-pages.md) whenever someone wants a custom
product page, new screenshots or store creatives and has not brought finished
material. A page is designed from the product. Do not collect a name, keywords
and images from the owner and pass them through.

Read, research, draft and render without asking. Stop twice: once to agree on
the direction before making final material, and once on the finished set. For
page design these two stops replace the checkpoints in [ASO](aso.md): put your
understanding, the diagnosis and any question of tone into the first. Every
write needs its own consent. Approval of a design is not consent to upload,
submit or publish it. That follows [consent](consent.md).

First settle which page this is. A request about one search intent, audience or
link is a custom page. "Redo my screenshots" or "my store page looks weak" is
usually the default page: improve what it already says, skip the overlap and
keyword-link checks below, and hand over as section 6 describes. Recommend a
custom page there only as an addition, with the reason.

## 1. Learn the product

Read the app before proposing anything:

- the current store page: copy, every screenshot in order and what each says.
  Open the public page and look at the images. Filenames, counts and checksums
  do not show what an image says;
- existing custom pages and drafts, from `custom-product-pages list`, so a
  suitable one is reused;
- the feature in code and in the running app: what the person does, on which
  device, under which conditions;
- limits that change a claim: OS and model support, permissions, free quotas,
  subscription and trial terms. Verify terms against App Store Connect;
- the brand: tone, colors, type, characters and approved source artwork;
- earlier owner decisions and rejections.

Before saying the app lacks something, look through its home screen and every
main entry point, not only the feature the page is about. A wrong "it does not
do that" misleads the owner and hides a selling point. When the behavior is
decided on a server you cannot read, claim only what the screen shows and ask
the owner about the rest.

Check that the source is current. If it is older than the live or TestFlight
version, look for newer branches on its remote before asking the owner for it.

Work with what is available. Without source code, a runnable build or App Store
Connect access, use the public page and captures the owner supplies, and list
what stays unverified. Ask only for what blocks the design. Without App Store
Connect, take sizes from Apple's public specification and say at the first stop
that keyword linking is unchecked: a phrase missing from the approved keywords
needs a reviewed app version before it can lead to the page.

Check that the released version contains the feature. If it does not, say so,
label captures as pre-release, and hold submission of the page until that
version is live, even when the owner asked to submit.

Write down what the default page already covers. A custom page that repeats it
has no reason to exist. Drop any claim you cannot support.

## 2. Bring a recommendation

Come with one page you would make and why: who is searching, the moment they
are in, the promise, the locale and the keywords. Use [ASO](aso.md) for demand,
rank and same-category listings, and `custom-product-pages distribution --term`
to see which terms can be linked. Say which terms you would leave out and why.
Mention an alternative only when it is a real choice. Show your understanding
of the product and this recommendation together, and get one reply before
producing final material.

Keep the first stop short enough to answer in one line: the promise, who it is
for, the lead title, the story in a few words per frame, and what the page
cannot do. Rough frames help. Ask only what changes the direction. Leave full
descriptions, keyword lists, device frames, sizes and submission details for
the finished set, and settle those you can with a stated default.

Say what the page can achieve. If current rank means few people will see it,
say so before the owner invests in material.

Avoid trademarks in the page name and keywords. Apple's product names count,
and so do variations: use “watch” rather than “Apple Watch” or “iWatch”, in
the page's language. Text that says what the app works with, such as “for
Apple Watch”, can name the product under
[Apple's trademark guidelines](https://www.apple.com/legal/intellectual-property/guidelinesfor3rdparties.html).
Choose the name with care: Pellar cannot rename or delete a page.
When the owner's idea breaks a rule or a fact, explain it and
offer the closest version that works.

## 3. Tell a story, one frame at a time

Give each image one moment from real use, in the order it happens. For each
frame show the owner the scene, the image, the title and the small text. If
the owner cannot feel the scene, fix the scene before polishing words. Each
frame needs its own screen: two frames that differ only in small details read
as one, so merge them or show another moment.

- Write as a person who has been in that situation would speak. Prefer the
  moment over the feature name.
- Follow the owner's tone. Ask how the page should feel if nothing shows it,
  then apply the answer to image and text alike.
- Keep each claim true for the reader's device and plan. Put a condition in a
  footnote when it does not fit the sentence.
- Check for lines that are the same or close, including paraphrases, and
  replace them. Scan the saved same-category listings for the scene and the
  promise of each line, not only its exact words. Web search often ignores
  quotation marks, so treat it as secondary. State what the search did not
  cover, such as text inside screenshots.

Draft the whole set with your own picks. Offer alternatives for the lead title
or a real question of taste, not for every line. Reuse the owner's own wording
when it works. Go frame by frame when the owner asks for that.

## 4. Make real material

Before layout, list the device groups the app supports, with the accepted sizes
and counts from `asset-library reference`. Recommend which to cover now and
which approved images to reuse, and name any group left without images.

- Capture the actual interface from a build of the released version, with
  synthetic data. Use a later build only for an unreleased feature, as above.
  Never draw or retouch app screens. Keep capture-only changes
  in a separate worktree and out of the app's history. Without a build, use
  owner-supplied captures and say which version they show.
- Make the set agree: the same order, trip or session, the same totals and the
  same clock across frames. Set data and time before capturing, for example
  with `xcrun simctl status_bar`. If a clock cannot be set, leave it as captured
  and tell the owner. Do not edit it in the image.
- Use one layout. Align titles, small text and devices across the whole set,
  including frames kept from the default page. Keep type sizes equal.
- Use brand characters and Apple product images as supplied. Do not tilt,
  cover, crop or add effects to a device image unless you have read
  [Apple's marketing guidelines](https://developer.apple.com/app-store/marketing/guidelines/)
  and they allow it. Without an approved device image, show the plain app screen
  and tell the owner. Do not draw a device.
- When changing a background, compare the app screen with its source pixel by
  pixel.

The header and the search result image are separate slots from screenshots.
Design them for their own job: the search image answers the query, the header
greets someone who has just arrived. Take sizes and safe areas from the
[current specification](https://developer.apple.com/help/app-store-connect/reference/app-information/creative-assets-specifications/)
and `asset-library reference`, and the OS versions that show them from
[Apple's asset guidance](https://developer.apple.com/app-store/asset-best-practices/).
Tell the owner those versions. Check both images at phone size.

## 5. Show it

The owner decides by looking. Put images in the conversation. A file path or a
description is not a preview. If the conversation cannot display images, build
one local page or contact sheet with every frame in order, open it for the
owner and confirm they can see it.

1. Open every render yourself first. Look for clipped or overflowing text,
   crowding, misalignment, wrong data and visible edges.
2. Show single frames while the story is being worked out, and the whole page
   once frames fit together. The full view has the page name, locale, keywords,
   promotional text, every image in order, header, search image and upload list.
3. Say what changed, what you recommend and what is still unverified. Collect
   feedback on the set. Ask separately only when one answer changes the rest.
4. Mark any frame, line or claim added since the direction was agreed, and say
   why it is there and whether the page works without it.
5. Apply feedback about one image to the others it affects. Then show the set
   again.

Call these mockups, also after upload. Pellar cannot render the storefront, so
do not promise a preview or upload to get one. The owner can look at the page in
App Store Connect once its material is uploaded.

## 6. Hand over to the write steps

Record the confirmed text, image order, keywords, facts behind each claim,
excluded options and the owner's decisions with dates. Freeze the approved
files, record their hashes and use those exact bytes in the sealed plan.
Changing an approved image makes a new asset that needs upload and review, so
tell the owner before replacing one.

For a custom page continue with [custom pages](custom-pages.md). Settled choices
carry over, so start at its step 2. For the default page use `guide --topic
asset-library` to prepare images without submitting, or `guide --topic
screenshots` as part of a version submission. Both need an editable app version,
and customers see the images only when that version is released. If none exists,
say so at the first stop and ask for the marketing version;
`app-store-versions prepare-draft` creates it. Copy changes follow
`guide --topic app-store`.

Preview each write in plain language, read the result back and report what the
owner can now see. After release, compare the live page with the approved design
and bring the first useful finding back as a proposal.
