# Changelog

[日本語](CHANGELOG.md) | **English**

This file records notable changes to StackNest. It follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/).
Releases are self-signed Universal builds (anonymous CN `StackNest Self-Signed`, a fixed identity so TCC permissions persist across builds; not Apple-notarized), distributed from [Releases](https://github.com/shelfsmith/stacknest/releases).

> **About versioning:** Tagged releases start at `0.8.0`. Earlier work was developed by phase (2.1–2.6) without explicit version numbers. The history before tagging is summarized under "Before 0.8.0 (phase-based, untagged)" at the end of this file.

## [Unreleased]

## [0.19.0] - 2026-12-29 — Reopening books from external viewers (Phase G91–G93)

### Added

- A new setting, Allow External Viewers to Reopen Books, lets you reopen books that StackNest handed over earlier, for example from the viewer's history (Settings ▸ View ▸ External Viewer; off by default). It works while Sync Reading Position with StackNest is on, and needs an external viewer that supports reopening. Only books in libraries on this Mac that are open and unlocked can be reopened. If StackNest isn't running, it starts, and hands over the book if your startup setting opens that book's library.

### Changed

- Settings, the list of sharing tokens and the QR code screen now hide tokens. Click Show to see one.
- Tokens copied from Settings are now also kept out of the history of clipboard managers that support this (copying from the list of sharing tokens already did this).
- In Settings, the server settings and the library settings, text that only explains a feature has moved into ⓘ hints. Hover over ⓘ to read it. Cautions, current status and the reason something is unavailable still appear on screen.
- Updated [StackNestViewerKit](https://github.com/shelfsmith/StackNestViewerKit), the component for external viewers, to 0.4.0.

### Fixed

- Data that can't be read as an image is no longer used as a cover. The current cover stays, and Edit Cover shows the reason. On a shared server, the recorded name of the cover image and the crop also stay the same when a cover can't be made, including when you go back to the automatic cover.
- When unlocking a locked library, or changing or removing its lock, fails, the message now tells an incorrect password from other reasons. If the server runs 0.18.5 or earlier, they can't be told apart, and the message asks you to check both.

**HTTP API** (if you use your own client)

- When the password is wrong, the 403 from unlocking (`POST /libraries/{lib}/unlock`) and from changing or removing a lock (`POST` and `DELETE /libraries/{lib}/lock`) now carries the header `X-StackNest-Refusal: password`, so you can tell it from other 403s.
- Updating a cover (`PUT /libraries/{lib}/books/{id}/cover`) now returns 400 when a cover can't be made from the chosen or automatically selected image, and changes none of the name, the cover and the crop.

## [0.18.5] - 2026-12-26 — Dependency updates and fixes for remote lists (Phase G89–G90)

### Changed

- Updated dependencies: Hummingbird 2.30.0 (and the networking packages it uses), GRDB 7.12.1, swift-argument-parser 1.8.2, Washi 1.29.1, Sparkle 2.11.1, and zip.js 2.28.2.
- The MCP server now requires `mcp` 2.4.1 or later. If you use it, reinstall its dependencies after updating, following `mcp-stacknest/README.md`.

### Fixed

- With newer versions of `mcp` (2.1.0 and later), a failed MCP call did not show the reason. It does again.
- In a remote library, changing a rating, the unread mark, a stamp or a cover, or removing books from a shelf, no longer shrinks a list you have scrolled through back to the first 100 books (or returns to page 1 in page view).
- In a remote library, columns such as Genre no longer stay empty after switching from the cover view to the list view or adding a column from the menu bar.
- In a remote library, results for the old and the new search text could be mixed right after you changed the search. They no longer are.

## [0.18.4] - 2026-12-25 — Fixes for the remote app and the Web (Phase G85–G88)

### Added

- The update window now shows the notes of every version newer than the one you have. When you skip versions, you can read there what changed in between (up to the 10 newest versions).

### Fixed

**Remote app**

- The first row is no longer hidden behind the column headers when you go back from a filter or a shelf to the whole list.
- Scrolling to the end of the list during a regular expression search no longer skips some of the books.
- Scrolling to the end of a long list no longer sometimes stops before all the books are loaded.
- When a search or a shelf change fails and leaves the list empty, a list missing its first books no longer appears.
- After you open and close a book, "Last Read" in the details now updates without selecting the book again.
- In Library Settings, Save now closes the sheet after you remove the lock.
- When a book is edited on another device, the columns above the list (such as Genre and Author) are now updated too.
- The detail pane no longer goes blank while edits keep arriving from another device or when the connection fails for a moment.
- When the library you have open is locked on another device, the unlock form now appears. When the lock is removed, the list comes back.
- After you unlock a library, or its lock is removed, the details of the selected book no longer stay empty.
- When you lock a library from its remote window, you can now keep using that window (before, what you did after locking was refused).
- When sharing or the library's key stops working, the selected shelf no longer changes to the whole library.
- When a stamp can't be applied, or the list of stamps can't be saved, the reason is now shown.
- Adding a stamp to the list after the list had failed to load could erase the existing stamps. This no longer happens.
- Books that couldn't be opened are no longer marked as read in the list.
- The token you enter on the connection screen is now hidden.

**Date Read**

- Date Read in the remote app's list and Last Read in the book details on the Web are now the date the book was last opened, the same as in the app's detail pane. Sorting by Date Read (Last Read Date on the Web) uses the same date. This takes effect when the Mac that shares the books is updated.

**Covers**

- You can now choose a PDF as a cover file (its first page becomes the cover). If the PDF can't be used, a message says so.
- When you crop a cover in a small window, the buttons at the bottom are no longer hidden.

**Web**

- When the server refused a request for a reason other than a lock, the unlock form or "This library is locked" could appear. The unlock form now appears only when the library is locked; otherwise a message says that the server refused.
- If the library turns out to be locked while you are reading or loading more of the list, the unlock form now appears.
- When the server refuses pairing, a message now says so (before, it was treated as if the token or link were wrong). On a device that isn't paired yet, you can try again.
- A loading error that arrives after you close a book no longer changes the screen you are looking at.
- Pages of books in a locked library are no longer saved on the device. Only the pages around the one you are reading are kept in memory, while the book is open. Even when "Full Prefetch (Tier 3)" is on in the reader settings, only nearby pages are loaded ahead in a locked library. If you leave while a page is loading and come back, that page is loaded again.

**CLI and MCP**

- The CLI could crash when the server (`--url` or `STACKNEST_URL`) wasn't written correctly. It now stops and shows the correct form.
- When you remove several books at once, it now stops at a failure that would affect the remaining books too, such as a lost connection or missing permission. It then lists the IDs of the books that were removed, that failed, whose result is unknown, and that were not processed. When it stops partway, the exit code is now 2 or 3, as with other commands, instead of 1.

## [0.18.3] - 2026-12-23 — Security review and fixes (Phase G77–G84)

> The whole StackNest code base was reviewed for security, and the problems found are fixed in this version. **If you use the shared server, the Web, the CLI or MCP, updating soon is recommended.**
> Defaults are now on the safe side, so some things work differently. Before updating, check the parts below that you use.
>
> - **Shared server:** by default, sharing tokens can no longer add books, relink books, or add or change watched folders.
> - **MCP:** it is read-only by default. Editing and file operations need environment variables to be set.
> - **CLI and MCP:** Local Control is off on new installs (if you already use StackNest, your setting stays as it is).

### Added

- Server settings have a new option, "**Accept Only Tailscale Connections**" (off by default). When it is on, the shared server accepts only connections through Tailscale and connections from this Mac.
- Server settings have a new option, "**Allow operations that specify file locations from the shared server**" (off by default). See Changed below.
- The Web library list has a new action at the bottom, "**Unpair This Device**". It removes the key and the cached pages stored on that device.
- The connection QR code and the list of addresses now show Tailscale addresses first, with a note on connections that are not encrypted (such as the LAN).

### Changed

**Shared server and remote app**

- **Adding books, relinking books, and adding or changing watched folders** with a sharing token is now refused by default. To allow it, turn on "Allow operations that specify file locations from the shared server" in the server settings. Relinking now needs an Admin sharing token instead of Edit (adding books and watched folders needed Admin already).
- The shared server answers only when it is opened by an IP address, `localhost`, or one of this Mac's names (its host name, its .local name, or its Tailscale MagicDNS name). Behind a reverse proxy that uses another name, it refuses. Behind an `https` proxy, writes may be refused. Opening it by its MagicDNS name needs macOS Local Network permission.
- When many requests arrive at once, the server handles them in turn and may refuse some while it is busy. The app, the Web, the CLI and MCP show why a request was refused. The app waits a moment and retries once by itself when loading the book list and when opening a book.
- Text written remotely, from the Web, or through the CLI or MCP can be up to 1,000 characters for Title and similar fields, and up to 10,000 characters for Memo. There is no limit when you edit a library stored on this Mac in the StackNest window.
- The shared server's library list no longer gives the number of books in a locked library (it shows "—" even after you unlock).
- The shared server, the CLI and MCP no longer move a folder to the Trash if it contains other books, a watched folder or a library, or if it can't be read in full.
- Unlocking a library now works only for the sharing token that unlocked it, so unlock again on a device you have paired again. The wait after several wrong passwords in a row now gets longer when it keeps happening (up to 5 minutes). Wrong passwords when changing or removing a lock are counted the same way.
- Covers replaced remotely must be images and are always recompressed. **Sending a PDF as the cover of a remote book from an app of 0.18.2 or earlier is refused.** Update both Macs to 0.18.3.

**Web**

- Scripts inside text EPUBs no longer run, and images and fonts on other servers are no longer loaded. External links open only for `http` and `https`.
- For books in a locked library, the pages stored on the device are removed when you leave the reader.

**CLI and MCP**

- On new installs, **Local Control is off**. To use it, turn on Settings ▸ General ▸ "Allow Local Control (127.0.0.1)".
- When you give the CLI a server (`--url` or `STACKNEST_URL`), also give it a key (`--token` or `STACKNEST_TOKEN`). A server alone is now an error.
- **MCP tools are now split into three tiers, `read`, `write` and `admin`, and the default is `read`.** Set `STACKNEST_MCP_TOOLS` to `write` to edit, or to `admin` for watched folders, sharing tokens and other administration.
- MCP tools that handle files (adding, relinking, setting watched folders, opening a library, moving to the Trash) work only inside the folders allowed by `STACKNEST_MCP_PATH_ROOTS`. **They are refused when the server is another Mac, and also when this Mac is given by its LAN or Tailscale address.**
- MCP results now mark text from the library as data. Sharing-token keys (including for a token just created) and library keys are never returned. See [`mcp-stacknest/README.md`](mcp-stacknest/README.md) for how to set it up.
- In the CLI and MCP, Finder tag operations on a locked library now need it to be unlocked first.

**HTTP API** (if you use your own client)

- Keys can no longer be given in the URL (`?token=`, `?lt=`). Send them in headers. The only key that still goes in the URL is the short-lived one from `POST /session`, for `GET /events` on the shared server. A sharing token itself is not accepted in the URL, even for `/events`.
- JSON bodies need `Content-Type: application/json` (otherwise 415).
- The Local Control endpoint answers only when `Host` is `127.0.0.1`, `localhost` or `[::1]` with the actual port. Using it from another port through ssh port forwarding no longer works. Requests that carry an `Origin` header (from a browser page) are refused as well.
- Replies that list or update sharing tokens no longer include the keys. When creating or updating one, `scope` accepts only `libraries`.
- The number of shelves, smart shelf conditions and filter values is now limited. Refusals because of load or a limit carry a `code` (`busy`, `value_too_long`, `too_many_values`, `too_many_conditions`, `too_many_shelves`, `scan_in_progress`, `image_too_large`).

**Folder books**

- Symbolic links that point outside the folder are no longer included as pages of a folder book. A folder that gathers images through links may show fewer pages.

**Components**

- [Washi](https://github.com/shunnag/Washi), the e-book component, is updated from 1.28.0 to **1.29.0**.

### Fixed

- In text EPUBs, changing the text size or the window size now returns to the sentence you were reading even when laying out the pages again takes a while.
- When the key of a remote library you unlocked stops working (for example, its password was changed on another device), opening or deleting a book now shows the reason and returns to the unlock form.

### Security

- File locations are checked more strictly wherever book files, folder books and covers are handled.
- Requests sent from pages of other websites are now refused: all of them on Local Control, and writes on the shared server.
- The Web pages now carry protective headers, such as limits on where content may be loaded from.
- Checks of sharing-token scope and library locks were reviewed and made consistent across operations.
- Release builds check downloaded components and signatures more thoroughly.

## [0.18.2] - 2026-12-09 — Regular expression search and groundwork for cancelling (Phase G74–G76)

### Added

- Books can now be found with regular expressions. In the search field (the app, the remote app and the Web), the HTTP API's `q`, the CLI and MCP, write `/pattern/` or `field:/pattern/` terms (`title`, `author`, `genre`, `series`, `keywordA`–`keywordC`, `neta`, `memo`, `filename`, `path`) separated by spaces to show the books that match every term. Matching is case-insensitive. `path:` (the full path) works only in the local app and on connections with Admin permission. Limits are 256 characters per term, 1,024 in total and 2 seconds per search; mistakes and stopped searches are reported as a message (HTTP returns 400 with a `code`). Regex search needs the server to be 0.18.2 or later.

### Changed

- The CLI `add` now tells you why a book couldn't be added: each one is printed to standard error as `path: reason [code]` (`code` is `file_not_found`, `folder_has_no_importable_pages`, `is_package` or `other`). The HTTP API's add reply gains `failures` (`path`, `code`, `message`), and MCP `stacknest_add` returns the reasons in English. The existing `failed` (the list of paths) is kept. With an older server, only the paths are shown as before.

### Fixed

- In a remote library, switching shelves or the sort order in quick succession no longer lets a late reply for an earlier choice replace the list (before, the list and count could show books for something other than the last choice).
- When a book changes on the Mac or another device while you are converting Japanese text in the Web search field, the list is now redrawn after the conversion ends instead of in the middle of it (before, the conversion could be cut off and the unconverted text searched).
- When opening a book or moving to another volume is cancelled, it now stops quietly (nothing cancels an open yet; this prepares for it). For local, offline and remote books (image books and EPUB) and for handing a book to an external viewer, a cancelled open no longer shows a message such as "Couldn't open the book", no longer opens the book in the built-in or an external viewer instead, and no longer treats it as having no next volume. The same book can be opened again right away. Real failures, such as a lost connection or a broken file, are reported as before.

## [0.18.1] - 2026-12-07 — Small fixes and test reliability (Phase G70–G73)

> The first version delivered by the in-app update after 0.18.0. It holds no large behavior changes, only small fixes and documentation upkeep.

### Added

- The CLI (`stacknest watch scan-now`, `watch import-existing --folder-id <id>`) and MCP (`stacknest_watch_scan_now`, `stacknest_watch_import_existing`) can now ask for a scan of the watched folders now and for a re-import of a watched folder.

### Changed

- HTTP API: Changing a library's import settings (`PUT /libraries/{lib}/import-config`) now returns the stored values, with `thickBookThreshold` kept within 5–100 (the same values a following GET returns).
- HTTP API: Removing the lock of a library that is not locked (`DELETE /libraries/{lib}/lock`) no longer sends a settings-changed event (`settingsChanged`), since nothing changes.
- HTTP API: `POST /local/libraries/close` now returns 500 instead of 400 when the app has not finished starting up (the same as opening).
- HTTP API: The cover update body may now omit `setCoverImageName` and `setCoverCropRect` (omitted means false, as documented).
- HTTP API: Scanning watched folders now (`POST /libraries/{lib}/watch/scan-now`) and re-importing them (`…/watch/import-existing`) now return 501 on a server with nothing to run the scan (re-importing then leaves the records unchanged).
- Scanning the watched folders now also works on the local endpoint (local control) that the CLI and MCP use.
- The Web reader's zip.js is updated to 2.25.1.
- The released app no longer contains the code-coverage instrumentation used for testing (0.18.0 and earlier included it).
- The "External Viewer" help section is shorter; the details for developers of external viewers are left to the StackNestViewerKit documentation.

### Fixed

- Package folders such as apps and StackNest libraries (`.stacknest`) are no longer imported as books (symbolic links to packages included).
- After switching to Dark mode, white stripes no longer linger in the empty part of the list.
- In the Web reader's book details, button labels no longer wrap on narrow screens.

## [0.18.0] - 2026-12-06 — In-app automatic updates, handing several books to an external viewer at once, Washi 1.28.0 (Phase G67–G69)

> StackNest now tells you inside the app when a new version is out and can install it for you.
> **If you are on 0.17.1 or earlier, replace the app by hand this one time.** From the next version on, StackNest will let you know.
> Most of the external-viewer improvements come from pull requests by [@qoo-oji](https://github.com/qoo-oji), the author of [qooViewer](https://github.com/qoo-oji/qooViewer). Thank you.

### Added

- **★ Automatic updates** ([Sparkle](https://sparkle-project.org) 2.10.1). StackNest checks for a new version about once a day and tells you when one is found. You choose whether to install it; nothing is replaced silently.
  - StackNest menu ▸ **Check for Updates…** checks at any time.
  - Settings ▸ General ▸ **Automatically Check for Updates** turns the automatic check off. The time of the last check is shown in the same section.
  - The check connects to GitHub (where StackNest is published) to fetch the list of versions and the new version. No information about your Mac is sent.
  - New versions and the version list are signed with the author's key (EdDSA); anything whose signature does not match is not installed.
- **Opening several books in an external viewer now hands the books for the same viewer over in one open**, as when you select several books in the Finder and open them.
  When the books take time to prepare (an archive on the network, for example), the ones that are ready are handed over every 2 seconds (PR #9 by qoo-oji).
  - Supporting apps are also told which books were handed over together and in what order you selected them. An app can, for example, open the first book and let you step to the next and previous ones (PR #10).
  - The notice about books that have not loaded is one per selection, even when the books are handed over in several batches (PR #8).
- The reference file handed to external viewers now carries the book's identity, and StackNest returns the page names when a viewer asks for them (PR #6, #7).
- Help has a new "Updates" section and opens the full bundled license text (ThirdPartyNotices.txt).

### Changed

- Updated [Washi](https://github.com/shunnag/Washi), used to show e-books, from 1.24.0 to **1.28.0**. It is more robust against broken or malicious EPUB files and opens them faster.
- Updated [StackNestViewerKit](https://github.com/shelfsmith/StackNestViewerKit), the component for external viewers, to 0.3.0.
- Opening a book at a page deep inside an archive now skips far pages and shows the page sooner (PR #12).

### Fixed

- A corrupt entry in the middle of an archive no longer stops the later pages from being read (PR #13).
- Stopping an e-book import partway could wrongly record the book as "not an image book", "no cover" or "cannot open".
- The released app no longer carries the development entitlement `get-task-allow`.

## [0.17.1] - 2026-10-19 — StackNestViewerKit 0.2.0, the package for external viewers

> StackNest itself behaves the same. This update is for external viewer authors.

### Changed

- Updated [StackNestViewerKit](https://github.com/shelfsmith/StackNestViewerKit), the package for external viewers, to [0.2.0](https://github.com/shelfsmith/StackNestViewerKit/releases/tag/0.2.0).
  The part StackNest uses (the reference file types) is unchanged apart from its version number, and reference files are the same.
  - 0.2.0 brings in ten pull requests from [@qoo-oji](https://github.com/qoo-oji), the author of [qooViewer](https://github.com/qoo-oji/qooViewer)
    (fixes on the viewer side of the package: a limit and order for concurrent requests, no requests after a permanent failure,
    a check on the book API path shape, and flushing the reading position at quit). Thank you for the careful review and fixes.

## [0.17.0] - 2026-10-18 — E-book typefaces and colours, wheel page turns, reading-position sync with external viewers, added file extensions (Phase G56–G65)

> This release lets you read e-books in the typeface and colours you like, and turns pages with the wheel and trackpad
> in the image viewer too. Remote books can now be handed to a supported external viewer without downloading them,
> and the position you reach comes back to StackNest. Adding non-standard file extensions was asked for in a 5ch thread.

### Added

- **★ Choose the e-book typeface** (Settings ▸ Built-in Viewer ▸ E-Book Viewer: "**Japanese Typeface**" and "**Latin Typeface**").
  - Japanese and Latin typefaces are chosen separately. With both set, letters and digits use the Latin typeface, while kana, kanji and
    Japanese punctuation such as "……" and "――" use the Japanese one. With only the Japanese typeface set, letters and digits use it too;
    with only the Latin one set, kana and kanji use the default typeface (the settings and the help say so).
  - For a typeface that isn't in the list, "**Other…**" at the end opens the macOS font panel with every typeface on the Mac.
    Choosing a typeface without Japanese characters for the Japanese setting shows a warning. A typeface missing on another Mac
    falls back to "Book's Own", and the setting is kept.
- **★ Choose the e-book background and text colours** (in the same section: "**Background (Light)**" and "**Background (Dark)**").
  - Presets are Standard / Cream / Sepia for light and Standard / Charcoal / Navy for dark. "**Custom**" lets you pick any
    "Background Color" and "Text Color" with colour pickers. A hard-to-read combination (low contrast) shows a warning.
  - "**Prefer Readability over Book Colors**" puts your chosen colours ahead of the text and background colours the book specifies.
    When the system's Increase Contrast is on, the custom text colour is not forced (so you don't get white text on white).
  - Typeface, background and colour theme changes apply to open e-book windows right away (the colour theme used to wait until
    you reopened the book). With "Match System", the colours also follow the system appearance when it switches.
- **★ E-books return to the same sentence.** StackNest remembers the sentence on screen when you close the book and opens with that
  sentence on screen, even if the text size or window width differs from last time. Changing the text size, typeface or spread
  while the book is open keeps the sentence you are reading on screen.
  - Positions saved before this release, and positions reached in the web reader, open from the reading progress (percentage) as before.
- **★ The image viewer turns pages with the wheel and trackpad too** (when the page fits the window). It follows the same rules as
  e-books: **one gesture turns one page** (one spread in spread view), and pausing briefly before scrolling again turns the next.
  Zooming with the wheel while the loupe is on, and panning while zoomed in, work as before.
  - New "**Turn Pages by Scrolling**" in Settings ▸ Built-in Viewer ▸ All Viewers (applies to both the image viewer and e-books;
    turn it off and the wheel no longer turns pages).
  - "Turn Pages with Horizontal Scrolling" and "Reverse Horizontal Scroll Direction" moved to All Viewers as well and now apply to
    the image viewer too. Your current values carry over.
- **★ Read books in a supported external viewer and sync the reading position back to StackNest** (Settings ▸ View ▸ External Viewer:
  "**Sync Reading Position with StackNest (Supported Apps Only)**").
  - It applies when images (archives, folders, PDF, image files) are set to open in an external viewer. StackNest hands the viewer a
    **reference file** (`.stacknestbook`) for the book; the viewer gets the pages from StackNest one at a time and writes the page you
    reach back (so Resume and the reading position in the list stay current).
  - **Remote books open in the external viewer too, without downloading.** The viewer is given 127.0.0.1 (this Mac only), and
    StackNest relays between it and the server. Relayed pages go into the remote cache, shared with the built-in viewer, and the pages
    around the one you're reading are prefetched in the background (every page if "Prefetch All Pages of an Opened Book" is on in
    Settings ▸ View ▸ Remote Cache).
  - Books in local libraries are handed over through the same endpoint. While this setting is on, the endpoint starts automatically
    even if Local Control is off, and accepts only per-book tokens.
  - The reference file holds **a token that can read only that book** (valid for 30 days). It is handed only to apps that declare
    StackNest support (supported apps); any other app opens the book as before. If the app hasn't loaded the book after 15 seconds,
    a notice offers "Open the Usual Way". Settings show whether the external viewer declares support and whether StackNest has
    confirmed that it loaded a book (with the date and version).
  - **No released viewer declares support yet.** Support for [qooViewer](https://github.com/qoo-oji/qooViewer) has been proposed
    upstream as [PR #1](https://github.com/qoo-oji/qooViewer/pull/1) and is awaiting review. The reference file format and the
    viewer-side package [StackNestViewerKit](https://github.com/shelfsmith/StackNestViewerKit) (MIT) are public, so any viewer can add support.
- **★ Add file extensions StackNest doesn't handle by default and treat them as an existing category** ("Edit…" next to
  "File Extensions" in Settings ▸ View ▸ External Viewer).
  - Add extensions such as `.tgz`, `.avif` or `.docx` and choose whether each is treated as an **archive, image, video or text**.
    Files with an added extension are handled exactly like books of that category (dropping and adding with "+", built-in or external
    viewer, and which external viewer). The standard extensions are listed with their categories (read-only).
  - When StackNest can't read the contents, the book opens in that category's external viewer even when the built-in viewer is
    selected, and its cover is the macOS **Quick Look thumbnail**. For books added before the extension, use "Regenerate Cover".
    Removing an extension doesn't remove any books; they're treated as archives.
  - Books whose contents can't be read are "Not applicable" in the integrity check, and the summary shows how many there are.
    An empty (0-byte) file counts as damaged.
- **★ StackNest reads tar**, and `cbt` and `tar` join the standard (archive) extensions. The standard `cbt` and `tar` are read only as
  uncompressed tar; a gzip-compressed tar (`.tgz` and the like) is read only under an extension you added as an archive.
  `.tar.bz2` and `.tar.xz` can't be read.
- **Tab / ⇧Tab page skip works in the e-book window too.** It counts pages of the whole book and moves forward / back by
  "Tab Skip Page Count" (it doesn't move until the whole book has been measured).

### Changed

- **★ Settings ▸ Built-in Viewer is split into three sections, "All Viewers", "Image Viewer" and "E-Book Viewer"** (the first-run
  wizard too), so the headings show which viewer each setting affects.
  - "Tab Skip Page Count" and "Show Spread by Default" moved to All Viewers and now apply to e-books too (with the spread default on,
    e-books open as spreads).
  - The page number setting is now "**Show Page Numbers per Chapter**".
- **"EPUB" now reads "e-book" across the UI, help, web and CLI** (Japanese 電子書籍). Places that mean the file format itself
  (such as "E-Books (EPUB)" and the option to use the EPUB title) keep "EPUB".
- **The help now describes wheel / trackpad page turns**: when they work (one gesture, one page; pause briefly for the next; not
  while a chapter is loading; the first direction you move decides vertical or horizontal) and the related settings.
- **The list no longer freezes during consecutive writes.** When books kept changing (running the CLI's `set` repeatedly, for
  example), the whole list was rebuilt for each change and the list stopped responding (on a 12,000-book library, one HTTP write
  took 0.97 s at the median). Only the changed rows are redrawn now, consecutive changes are applied together, and the browser
  pane's counts are computed off the main thread (in the same measurement, 5.3 ms per write; the CLI's `set` went from 0.96 s to 0.13 s).
- **The HTTP API documentation (OpenAPI at `/docs`) now covers every operation (85)**, up from 35. Grants, shelves, integrity,
  maintenance, settings, presets, locking, SSE, relinking, restore, cover replacement, the Local Control routes and more were
  added, and the authentication section was rewritten for the current three tiers (read, edit, admin). A CI test now catches routes
  and documentation that disagree.
- [Washi](https://github.com/shunnag/Washi), which renders e-books, is updated from 1.22.0 to **1.24.0** (via 1.23.0).
  - 1.23.0 includes two changes found while developing StackNest and sent upstream ([#12](https://github.com/shunnag/Washi/pull/12)
    and [#13](https://github.com/shunnag/Washi/pull/13)): a fix for the wheel not turning pages in spread view partway through a
    chapter of a vertical-text (or right-to-left horizontal) book, where the screen only moved and snapped back, and a setting to
    stop wheel page turns (used by "Turn Pages by Scrolling"). Thank you to [shunnag](https://github.com/shunnag) for merging them
    and refining them further.
  - 1.24.0 no longer reports the chapter-start position before landing on the saved sentence when a book opens, which makes
    returning to the same sentence more reliable. Continuous scrolling is also lighter, and measuring the whole book's page count
    can resume where it left off.
- The reference file types handed to external viewers now come from the separately published package
  [StackNestViewerKit](https://github.com/shelfsmith/StackNestViewerKit) 0.1.0 (for external viewer authors; the reference file
  contents are unchanged).

### Fixed

- **In the English UI, menu, tab and button names in the help didn't match the names on screen** (a dozen or so). They now match,
  and a test catches mismatches.
- **In the English UI, the default names of filename format presets and sharing tokens appeared in Japanese in the edit fields.**
  The edit fields now show the English names, and opening and closing a field without changes no longer rewrites the stored value.
  A duplicated preset is named in the "Default copy" form.
- The line for an integrity check that itself failed changed with the requester's language in the API and `--json` output. It is
  now a language-independent value, translated only for display.
- On a Mac with English as the language and Japan as the region, some of the list's sorting rules didn't take effect.
- **Opening a library whose path contains "library" from Finder could open a second window left with a spinning indicator.**

### Security

- **Change notifications for libraries the sharing server doesn't serve reached remote SSE clients** (low severity). For a library
  that was open but not shared (or whose sharing was turned off), only the library UUID, book IDs and times reached clients connected
  with a key that can see all libraries (book contents returned 404 and couldn't be read). Notifications for libraries that aren't
  served are no longer sent.

## [0.16.0] - 2026-09-27 — English UI (Phase G55)

### Added

- **★ English UI**: every screen of the Mac app, the in-app help (⌘?), the web library and reader, and the output of `stacknest-cli` and MCP are now available in English.
  The language **follows macOS** (to run StackNest alone in another language, choose it in System Settings ▸ General ▸ Language & Region ▸ Applications).
  - The web UI follows the browser language (override with `?lang=ja` / `?lang=en`). Server error messages come back in the requester's language.
  - `stacknest-cli` help and messages follow the macOS language and can be forced with `STACKNEST_LANG=ja|en`. **`--json` output is identical in every language**, so scripts that read it need no change.
  - The MCP (`mcp-stacknest`) tool descriptions are now in English.
  - Values stored in libraries and filenames (default book-type names, the names written by `@type`, and default names such as Favorites) are unchanged, and the Japanese UI looks exactly as before.

## [0.15.1] - 2026-09-26 — Books dropped while a shelf is shown now go into that shelf, Washi 1.22.0

> [@gsugawara](https://github.com/gsugawara) reported this bug and proposed a fix in
> [PR #4](https://github.com/shelfsmith/stacknest/pull/4). Thank you for both. The contributed commit is included with its
> authorship intact; on top of it we handle a selection change during the import and books that were already in the library.

### Fixed

- **★ Dropping book files from Finder while a manual shelf or Favorites is shown did not put them into that shelf**:
  they were added to the library but not to the shelf on screen. Dropped books (and books added with the toolbar's
  "+") now **also go into the shelf being shown**. While the library, a smart shelf or Recent Items is shown, they are
  only added to the library, as before.
  - Files of **books already in the library** are put into the shelf too. The notice then reads
    "N items were already in the library, so they were only added to the shelf".
  - The target is **the shelf shown when you dropped**. Selecting another shelf in the sidebar while a large folder is
    still importing does not redirect the books there, and if that shelf is deleted during the import, nothing is added to it.

### Changed

- **Washi, which renders EPUBs, is now 1.22.0** (the upstream release). It brings the fixes made after 1.21.0:
  - Moving to an item that cannot be shown (for example one with no renderable fallback) could leave the reader on the
    previous page and unresponsive. The move is now refused and the previous page stays. Page turns skip such items,
    and if nothing displayable remains, that counts as the end of the book.
  - When a chapter fails to load, the last shown position is reloaded, and the page number no longer stays missing after such a failure.
  - Rapid moves (holding a key, for example) no longer flash the previous page or the margin colour at chapter
    changes, and the previous page shown during a chapter change no longer keeps the old colour theme after you change it.

## [0.15.0] - 2026-09-26 — Easier EPUB reading (whole-book progress, resume, volume turns in the same window), page-turn effects, a separate EPUB external viewer (Phase G54)

> This release makes EPUB comfortable for everyday reading: you can see where you are in the whole book, choose
> whether to resume, and move to the next volume without the window closing. The external viewer can be chosen for
> EPUB separately from images, and offline books can open in external viewers too. Settings gain a
> "Built-in viewer" tab that gathers the viewer settings and key bindings.

### Added

- **★ The EPUB window shows whole-book progress** ("N / M" and a progress bar), the same display as the image
  viewer. It appears when the book opens and on page turns or mouse movement, then fades after a moment. Until the
  whole book has been measured it reads "**計測中…**" (measuring), and the bar is estimated from the chapter position.
  - A percentage jump made while measuring now says it moved by chapter ("計測中のため章単位で移動").
  - The per-chapter page number (folio) under each page is now hidden by default; turn it back on with
    "**EPUB のノンブルを表示**" (Show EPUB folio) under Settings ▸ Built-in viewer.
- **★ Opening a partly read EPUB asks "続きから読みますか？"** (resume / start over), as image books already do.
  A book still at its first page is not asked about.
- **★ EPUB volume turns now stay in the same window** (previously the window closed and reopened). If the next
  volume has a saved position, you are asked whether to resume.
  - When the next volume is a text EPUB, **the image viewer (zip and so on) hands over to the EPUB window** (it used
    to stop with "次の巻を開けません（0ページ）"). The EPUB window likewise hands over to an image volume.
  - After such a switch, full screen **follows the destination's setting** ("Open full screen (images)" /
    "Open full screen (EPUB)"). Between two full-screen windows, the new one waits until the old one has left full
    screen, so no plain window flashes up and no alert sound plays.
- **★ Page-turn effects** (Settings ▸ Built-in viewer ▸ "**ページ送りの演出**": none / fade / slide; default none).
  **One setting for both the image viewer and EPUB.** It applies to turns to the adjacent page and to the slideshow,
  not to jumps or volume changes, and is skipped while a key is held down or when Reduce Motion is on.
- **EPUB colour theme** (Settings ▸ Built-in viewer ▸ "**EPUB の配色**": follow the system / light / dark).
- **More ways into cover editing, per format.**
  - "Edit cover" now works for **EPUB and PDF** (pick an image inside the EPUB, or a PDF page), remotely too.
  - For video, the context-menu item is now "**シーンから表紙を選択…**" (Choose cover from a scene…, renamed from
    0.14.3's "Choose a scene from the video…"), and the chosen scene **can then be cropped**. Pressing "決定"
    (Done) without cropping uses the whole scene.
  - "Edit cover" is now shown disabled for single image files (it only ever said the format was unsupported).
- **Use the EPUB title at import** (Settings ▸ Import ▸ "**EPUB の題名を使う**"; off by default). It can be
  overridden per library and set from the CLI / MCP as well, and applies only when importing (until now the EPUB
  title was never used; the title always came from the file name).
- **Text EPUBs in the web reader**:
  - Pages holding a single image (cover, illustrations) are shown **full screen without margins**, letterboxed in the
    background colour like zip books.
  - The book's detail sheet offers "**続きから読む / 最初から**" (resume / start over) for a partly read book, as it
    does for zip books.
  - The top and bottom bars now float over the page like the zip reader's, and **a tap in the middle of the screen
    shows or hides them**.
- In a remote library, **"オフラインから削除" (Remove from offline) is now also in the list (table) view's context
  menu**; it used to be in the grid view only.

### Changed

- **★ EPUB can have its own external viewer.**
  - Under Settings ▸ Display ▸ Viewer, built-in vs external is chosen separately for "**images**" (archives, folders,
    PDF, image files) and "**e-books (EPUB)**". If you had chosen the external viewer, EPUB stays external after the
    update. The first-run wizard's choice sets both.
  - The external-viewer assignments gain an "**電子書籍**" (e-book, .epub) row. EPUB used to belong to "テキスト"
    (text) and could only use the same app as PDF. When unset, the default viewer is used.
- **★ Offline (downloaded) books can open in the external viewer** too, for formats set to external (video
  included). The external viewer receives a file named after **the book's title** rather than an internal number
  (a hard link, so no extra disk space). A book whose page count the built-in viewer cannot read now falls back to
  the external viewer, as it already did locally.
- **Settings has a new "Built-in viewer" tab**, holding the built-in viewer settings formerly under "Display" and the
  key bindings formerly in their own tab. Key bindings collapse per section (closed by default), and each section
  shows how many keys differ from the defaults. The settings window no longer grows taller than the screen.
- Updated upstream [Washi](https://github.com/shunnag/Washi) from 1.17.0 to **1.21.0**.
  - 1.21.0 includes two fixes found while developing StackNest and sent upstream: removing the flicker at chapter
    boundaries and image pages (a brief blank page, text reflowing after it appeared, images stretching before
    settling) ([#9](https://github.com/shunnag/Washi/pull/9)), and showing single-image items (covers,
    illustrations) without margins ([#10](https://github.com/shunnag/Washi/pull/10)). Thanks to
    [shunnag](https://github.com/shunnag) for merging them.
  - 1.19.0 makes the whole-book page count accurate (a chapter that timed out was counted as one page), and 1.18.0
    hardens against malformed ZIPs and deeply nested XML.
  - **Since 1.18.0, EPUBs containing two files with the same name no longer open** (an upstream safety measure).

### Fixed

- **The EPUB window did not remember its position and size** (it always opened centred at the default size).
- **The viewer said there was no next volume when the next volume merely could not be opened.** When the next
  volume's file is missing it now shows "次の巻を開けません（ファイルが見つかりません）" (cannot open the next volume —
  file not found), and when a remote volume cannot be fetched (sharing stopped, library closed, and so on) it shows
  "次の巻を開けません". The current book remains readable.
  - **The EPUB window** used to close first and then report the missing file. It now stays open. When folder access
    permission is needed, the volume is still reopened so the permission prompt can appear.
- **Opening a downloaded remote EPUB while the server was unreachable could overwrite the server's reading position
  with the start of the book.** The position is no longer saved until you move.
- Remote "Edit cover" now waits up to 60 seconds for the candidates (the server reads the whole archive, which takes
  time for large ones), and failures are logged instead of silently leaving the list empty.
- Images sent by the sharing server that carry **EXIF orientation** are now handled correctly: the rotation is
  applied even when no downscaling is needed, and images whose orientation swaps width and height are no longer
  sent without being downscaled.
- In the web app added to the iPhone home screen, iOS 27's blur at the top edge covered a large part of the top of
  the screen. This is reduced (the effect belongs to iOS itself, so a slight blur at the top while scrolling remains).

### Known limitations

- **EPUB support is still beta** (illustrations in text books do not form spreads, no full-text search or table of
  contents, and so on; see "EPUB を読む（ベータ）" in the help).
- **The app's interface and help are largely Japanese in this release.** An English interface and help are planned
  for v0.16.0.
- Reading position advanced in a remote EPUB while the server was unreachable is not sent to the server afterwards.

## [0.14.4] - 2026-09-12 — EPUB reading uses the built-in viewer's keys (Phase G51)

> The EPUB window's keyboard handling was a separate world from the built-in viewer. This release brings the two
> together, and fixes `Home` / `End`, which only ever reached the ends of the current chapter.

### Added

- **★ EPUB now uses the same key bindings as the built-in viewer** (G51). The table under
  Settings ▸ Viewer ▸ Key bindings drives the EPUB window too, so **rebinding a key changes it for EPUB as well**.
  The help overlay (`?` / `h`) appears in the window, with the actions EPUB cannot perform hidden.
  - **`Home` / `End` now go to the first / last page of the book** (previously the current chapter's ends).
  - **Number keys jump by percentage through the whole book** (`0`–`9`).
  - **`d` toggles spread / single page**, **`+` / `-` / `=` change the text size** (`=` returns to 100%).
  - **`f` toggles full screen**, with a new **"Open EPUB full screen"** setting, independent of the image viewer's
    (off by default).
  - **`s` starts and stops auto-advance** (honouring the interval and the end-of-book setting), **`[` / `]` move
    between volumes**.
- Updated [Washi](https://github.com/shunnag/Washi) from 1.16.1 to **1.17.0**: vertical text now renders
  **tate-chu-yoko** (horizontal digits inside vertical lines), and chapter turns are faster.

### Fixed

- **Offline copies were saved under the wrong extension.** The extension was guessed from the file's first bytes,
  so EPUB, CBZ, RAR, 7z and video all landed as `.zip`. The server's original extension is now used, and
  **files already downloaded are renamed at launch** — no re-download needed.
  - As a result, **a downloaded EPUB would not open as an EPUB offline**. Fixed.
- Menu shortcuts such as `⌘1`–`⌘5` (rating) were swallowed by the EPUB window and triggered other actions.
- Turning past the last page of an EPUB ignored the end-of-book setting; it now matches the built-in viewer.

### Known limitations

- The page number under the EPUB window counts **within the chapter**, not the whole book. A whole-book progress
  indicator is coming in the next release.
- A percentage jump made before the whole-book page count finishes measuring lands at a chapter-level approximation,
  which differs from where it lands afterwards.

## [0.14.3] - 2026-09-08 — Video thumbnails (automatic frame plus manual scene picking, Phase G50)

> Built from a request on a 5ch thread for video thumbnails. A frame is picked automatically at import,
> and if you do not like it you can choose another one with a seek bar.

### Added

- **★ Videos now get a cover** (G50, **MP4 / MOV / M4V**): at import a frame is generated at **10%, then 25%,
  then 50%** of the duration, and the **first one that is neither black nor a flat colour** becomes the cover,
  so a video that opens on black or a logo still shows its content.
  - **The scene can be re-chosen**: the cover's context menu gains "**Choose a scene from the video…**",
    which opens a player with a seek bar.
  - **The chosen moment is remembered**, so "Regenerate cover" rebuilds **the same scene** — unlike setting an
    external image as the cover.
  - Video covers also appear in **remote libraries and the web reader**; scene picking is local-only.
  - **MKV / WebM / AVI are out of scope**: AVFoundation cannot open them, so they import without a cover.
  - "Edit cover" (picking a page inside an archive) is disabled for videos, which have no pages.

### Fixed

- After picking a scene, **Revert to automatic** and **Undo** restored the database but left the **thumbnail on
  disk showing the chosen scene**. Thumbnails are now rewritten regardless of format, which fixes PDF, EPUB and
  single images at the same time.
- Frame generation had **no time limit**. It now gives up after 20 seconds so one video cannot stall an import.
  - The three candidates share one image generator, so **a timer armed for an earlier candidate could cancel a
    later one that was still decoding**, making a valid but slow video report no usable frame. Fixed.
- The brightness test misjudged **dark scenes as black** because it used the wrong colour space.

### Known limitation

- **Video thumbnails cannot be cropped.** The crop UI lives inside "Edit cover", which is disabled for videos.
  This will be addressed separately.

## [0.14.2] - 2026-09-08 — Washi 1.16.1 (upstream fixed the key-input crash)

> The bug found while building the EPUB support in `0.14.0` and
> [reported upstream](https://github.com/shunnag/Washi/issues/3) has been fixed by its author,
> [shunnag](https://github.com/shunnag), in [Washi 1.16.1](https://github.com/shunnag/Washi/releases/tag/1.16.1).
> The StackNest-side workaround is removed and the upstream fix takes over. Thank you for acting on the report.

### Changed

- **Washi updated to 1.16.1, and the keyboard workaround removed**: pressing `-`, Esc or `+` (without ⌘) in the
  Washi window crashed the app through an infinite recursion between `EPUBReaderView.keyDown` and the web view.
  Upstream fixed it, so the StackNest-side workaround that turned off the reader's key handling
  (`handlesKeyboardNavigation = false`) is gone.
  - While the workaround was in place, **keys StackNest does not handle were swallowed** instead of travelling up
    the responder chain (the container passed the key to its delegate and stopped there). With the default
    restored, those keys propagate normally again.
  - Page turning is still owned by the native key monitor: the keys Washi's JavaScript handles (arrows, Space,
    PageUp/Down, Home, End) are all consumed by the monitor first, so nothing is handled twice.

## [0.14.1] - 2026-09-07 — Stackroom library import fixes (Phase G49)

> [@gsugawara](https://github.com/gsugawara) reported two bugs and proposed a fix in
> [PR #2](https://github.com/shelfsmith/stacknest/pull/2). **Both were real**, and neither reproduced on our own
> library, so they had gone unnoticed. Thank you for the report and the patch. The contributed commit was taken
> in with its authorship intact, and the fix was then reworked to sit in the import layer and to report what it
> could not recover.

### Fixed

- **★ Importing a Stackroom library could leave a book with no path** (G49): Stackroom omits `Path` for books
  registered in its early years, and those books were imported with no location at all. A book without `Path`
  now **recovers its location from the cover image path**, and the import reports how many books were recovered.
  - A cover pointing at the archive itself (zip / rar / 7z / PDF / EPUB) is used as-is; a cover pointing at an
    image inside a folder yields that folder. Books known to be archives, Stackroom's own thumbnail cache and
    relative paths are excluded: leaving the path empty (and relinkable) beats pointing at the wrong place.
- **★ Importing a Stackroom library could produce no shelves at all** (G49): the playlists were decoded as one
  array, so **a single malformed playlist wiped every shelf**. Playlists are now decoded one at a time, and only
  the unreadable one is skipped.
  - `ItemView` / `ToolTab` are read whether written as booleans or integers, and a missing `Items` or `Type` no
    longer fails the entry.
  - Book references that are not integers no longer discard the whole shelf membership; what parses is kept.
  - Unreadable smart-shelf conditions, and a `Playlists` key that is not an array, are reported instead of
    silently dropped.
- Import warnings were **never shown to anyone**. The CLI now prints them on stderr, and importing from the app
  logs them.

## [0.14.0] - 2026-09-06 — EPUB support (beta), metadata-based renaming from the CLI / MCP, display polish (Phases G44–G48)

> Eight phases and 105 commits since `0.13.0`. **The headline is EPUB support, shipped as a beta**
> (it reads; the rough edges are listed under "Why beta"). EPUB parsing and the Mac reader are built on
> [Washi](https://github.com/shunnag/Washi) (MIT); the web reader uses [foliate-js](https://github.com/johnfactotum/foliate-js) (MIT).

### Added

- **★ Read EPUBs (beta)** (G48-1 to G48-4): covers and metadata (title, author, language, binding direction) come from the
  EPUB at import, and a double-click opens the book.
  - **Mac**: a dedicated window with vertical text, ruby, spreads and right-to-left binding. Font scale with ⌘+ / ⌘− / ⌘0
    (JIS keyboards included), remembered as a setting. ← → Space PageUp/Down ↑ ↓ Home End turn pages. The reading
    position (chapter + progress) is saved per book.
  - **All-image EPUBs (manga)** open in the **existing image viewer** instead of the EPUB reader, so spreads,
    right-to-left binding, zoom, the loupe and volume navigation all apply.
  - **Web reader** (browser, iPad / iPhone): text EPUBs render through foliate-js with vertical text, ruby and
    right-to-left binding; font scale is remembered per device. Image books use the existing page reader.
  - **Remote libraries (StackNest on another Mac)**: text EPUBs are fetched and cached, then opened in the same
    window as local books. Downloaded books read offline too.
  - **The reading position is shared** across Mac, web and remote (chapter + progress is the source of truth;
    engine-specific locators are only reused by the same engine).
  - **Binding direction is written to the book at import**: the EPUB's declared `page-progression-direction`
    when present, otherwise a direction resolved from vertical-writing CSS and similar signals. Books with no
    signal are left alone and follow your global default (right-to-left). A right-click override still wins.
  - **Why beta**: illustrations inside text books do not form spreads. No search, table of contents or
    annotations. Some EPUBs (e.g. with Kobo-specific CSS) lay out oddly. Web EPUBs cannot be saved offline.
    Positions read remotely on a Mac and positions read offline are not synced with each other.
- **★ Metadata-based file renaming from the CLI / MCP** (G47): `stacknest-cli rename-files` and the MCP tool
  `stacknest_rename_files`, sharing **the same decisions** as ⇧⌘R in the GUI (conflicts, empty names and names over
  255 bytes are skipped). New tokens **`@series` / `@volume` / `@keywordC`**; volume numbers are **zero-padded per
  series**. Locked libraries accept a library token, like every other endpoint.
- **Turning a column on scrolls the list to that column** (G44), whichever way you toggle it (menu, header
  context menu, settings).
- Open-source credits in About, Help and the README.

### Changed

- **Grid cells are the same locally and remotely** (G45 / G46): 2:3 cover slot with rounded corners and a shadow,
  the unread mark at the cover's bottom-right, an author line in both. The slot itself is transparent; the mark,
  shadow and selection ring attach to the cover image.
- Washi updated to 1.16.0 (G48-4). Upstream fixed the image-page rendering bug (upstream Issue #1), so the
  host-side workaround is gone.

### Fixed

- Renaming: a book whose tokens are all empty became a hidden extension-only file; names over 255 bytes failed;
  a dialog appeared for every failure (G47). `BookRow` → `BookRecord` conversion dropped series, volume and cover name.
- Reloading a remote library reset the horizontal scroll position (G44).
- EPUB (found in the G48 smoke tests): blank covers and illustrations; images overflowing during resize; ⌘+ not
  working on JIS keyboards; a crash on `-`, Esc or `+` in the Washi 1.16 window (upstream Issue #3, worked around
  on the host side); the web reader's default font scale being halved; a blank page when the saved position
  pointed at a non-existent chapter (web).

### Security

- The release CI's personal-information leak check now reads its patterns from a repository secret instead of
  the workflow file, and the public history was rewritten to remove identifiers that had leaked into it.
  gh writes and pushes are guarded so they only go out under the project's public account
  (`Scripts/gh-guarded.sh`, pre-push hook).

## [0.13.0] - 2026-08-27 — Two-way Finder tag sync, a loupe, and notices rebuilt (Phases G37–G42)

> Six phases and 74 commits since `0.12.1`. **The two headline features are Finder tag sync and
> the viewer loupe**, both asked for in a 5ch thread.

### Added

- **★ Finder tags and library metadata, kept in sync both ways** (G39): pick one field per
  library and it stays in step with the file's macOS Finder tags. Tags added in Finder reach
  the library; edits in the library reach Finder. **A tag removed on either side is removed on
  the other** — the sync remembers what it last saw, so a deletion is a deletion rather than
  something a plain union quietly restores.
  - It runs when a library opens, and when you ask for it (toolbar button, or the library settings).
  - **Cost does not grow with the library.** Spotlight returns only the tagged items, so a
    12,000-book library reconciles in 0.4 seconds measured. Nothing walks every file's xattrs.
  - **Tag colours survive.** StackNest has no notion of colour, and does not strip the ones you set.
  - **Six fields can sync** (genre, author, neta, keywords A/B/C). **Series cannot**: it holds one
    value, and a legitimate name like `Love, Chunibyo & Other Delusions` splits into two Finder
    tags — delete one and half the series name goes with it.
  - On a volume with Spotlight indexing off, **only the library-to-Finder direction works**, and
    the app says so. Being told it cannot work beats syncing silently failing.
  - A Finder tag whose name contains `, ` collides with the field separator, so it is left alone
    and reported rather than broken in half.
- **★ A loupe in the built-in viewer** (G38 / G40): a magnifier over part of the page, bound to
  whichever key you like in the viewer key settings.
  - **Scroll to change magnification** — continuous on a trackpad, stepped on a wheel.
  - **Shape** (circle or square) and **size** (small, medium, large) are settings.
  - The magnified area is re-decoded, so it stays sharp instead of enlarging blur.
- **Finder tag reconciliation from the CLI and MCP** (G39): `stacknest-cli finder-tags`
  (`status` / `set` / `resync`) and the matching MCP tools. They call **the same routine the menu
  does**, so a locked library still refuses and two runs still cannot overlap. 127.0.0.1 only.

### Changed

- **How a failed import tells you** (G41): the watch-folder summary used to disappear after five
  seconds and that was all. **A run with failures now stays until dismissed**, and "Details"
  lists **which files failed and why** — information that previously had nowhere to go. A close
  button is always there. **A later success no longer buries a failure you have not read.**
- **Toolbar labels** (G42): right-click → Icon and Text left some controls unnamed. They all have
  names now, and the segmented controls gained accessibility labels as well.
- **Settings writes hold on longer** (G37): a write is now flushed every two seconds during a long
  drag, where the old 500ms-after-the-last-change rule meant a continuous drag never wrote at all.
  The remote settings database waits up to two seconds on `SQLITE_BUSY`.

### Fixed

- **`stacknest-cli library close` sometimes did not close** (found while building G39): it
  reported success and did nothing, and once that happened the library could not be closed until
  the app restarted. It now **confirms the library closed before reporting success**.
- The loupe vanishing or drifting on page turns and layout changes (G38).
- Closing a library now stops the folder watcher before flushing settings (G37).

### Development notes

- Three device smoke rounds (G39, G40, G41). **Codex reviewed G39 nine times**, finding real
  defects in seven of them; severity fell from "could lose every tag in a library" to "one book"
  to "only libraries spanning several volumes".
- Tests: `swift test` **2140** (2046 at `0.12.1`), App layer **178** (116).

## [0.12.1] - 2026-08-14 — Lighter drag interactions, and cleanup when an import is interrupted (Phases G34–G36)

> Rolls up three maintenance phases since `0.12.0`. No new features.
> **You will notice it when using the app while a file damage check is running, and when
> dragging column dividers, the grid size slider, or the window itself.**

### Changed

- **The app no longer bogs down during a damage check** (G34): the scan now runs on a dedicated
  thread under low-priority I/O, and its reads no longer flush the buffer cache. Re-reading a
  thumbnail mid-scan went from **71.8ms to 0.09ms**. The scan itself also got faster —
  1.41 to **1.35 seconds per book** — and its verdicts across 993 books match the old code exactly.
- **Watch-folder scanning moved off the main thread** (G35): less stalling when activating the
  window or scrolling. Main-thread busy time went from **2.7–2.8% to 0.0%**.
- **Column widths, grid size and window position are now written once per gesture** (G36): these
  fire continuously while you drag, so a single drag meant tens to hundreds of disk writes.
  **This matters most when your library lives on an external hard disk or an encrypted disk image.**

### Fixed

- **Advancing to the next volume did not update the list right away** (G34 / G35): the database
  recorded the book as read, but the browser kept showing it as unread until reopened.
  Fixed for both local and remote libraries.
- **An interrupted import could leave a half-imported book** (G36): closing a library while a
  watch-folder import was running let the import run to completion and **write into the
  already-closed database**. It now stops at a book boundary, and whatever was imported stays
  (interruption is not a reason to discard books that did land).
- **Remote library column widths and grid size were not always saved** (G36): remote windows
  persist settings through a different path than local ones, and the write-out at quit was not
  reaching them. Also fixed a case where, with several remote windows open, **an older value
  could overwrite a newer one**.

### Internal

- RAR test specimens are now committed to the repository so the RAR path is exercised in CI
  (it was skipped there, because the `rar` command is not available on the runner).
- Automated tests: **1978** via `swift test` and **115** in the app layer (1904 / 90 at `0.12.0`).

## [0.12.0] - 2026-08-08 — Share-token permissions, CLI / MCP automation, remote-operation wrap-up, rendering performance, and security (Phases 4.2d–4.2f, C, G3, G4, G12b, G15–G22, G27, G29)

> Distributed as a pre-release: `v0.12.0-rc.1` (2026-07-07) / `v0.12.0-rc.2` (2026-07-18) / `v0.12.0-rc.3` (2026-07-25). Rolls up everything added since 0.11.0 (Phase 4.2). Highlights: per-recipient sharing permissions (tokens), control from the command line / AI agents, watch-folder auto-import, a persistent on-disk cache for remote viewing, setting an external image as a book's cover, plus a remote-parity wrap-up (watch-folder tab, admin maintenance, undo/redo) and built-in viewer stabilization.
>
> **Added since rc.3:** the **file damage check** (dedicated window / CLI / MCP, usable over a remote connection) and a **security fix to library locks** — changing one now requires the current password too. If you use locks, updating from rc.3 or earlier is recommended (see Security below).
>
> **New in rc.3 (2026-07-25):** page turning in the built-in viewer is now tuned per CPU architecture (fixing pages that would not advance at all on Intel, and stalls a few pages in on Apple Silicon), web reader feel (drag-to-turn, spatial navigation), a subfolder import mode for watch folders, per-book cover regeneration, progress and cancellation for remote deletes, and **security hardening for the server and remote connections**. If you share libraries with anyone, updating from rc.2 or earlier is recommended (see "Security" below).

### Added

**Sharing & permissions**
- **Share tokens (access tiers)**: issue per-recipient tokens with **read / edit / admin** permission and a scope (which libraries are visible). Server settings gain a token list (renameable) and a **per-token QR / URL**.
- **Live token changes**: creating / renaming / regenerating / revoking a token takes effect **without restarting the server** (old tokens are invalidated immediately).
- **Delete books remotely (admin)**: with an admin token, remove / trash books remotely from the list / grid context menu.

**Automation (CLI / MCP / API)**
- **Headless CLI `stacknest-cli`**: drive local / remote libraries from the command line (`libraries` / `list` [filter, browse, sort, scope, fields] / `add` / `rm` / `set` / `detail` / `facets` / `shelves` / `me` / `shelf` CRUD / `watch` / `lock` [password via stdin] / `import` / `relink` / `dedup` / `unlock` / `grant` / `stamp` / `label`). Bundled with the app; connects with a local-access token.
- **MCP server `mcp-stacknest`**: a Model Context Protocol server wrapping the CLI, so AI agents can browse, edit, import, and manage share tokens.
- **OpenAPI 3.1 + Redoc**: the local endpoint is now API-only and serves Redoc API documentation at `/`.

**Import**
- **Watch folders (auto-import)**: watch folders and auto-import archives / image folders dropped into them (per-folder naming presets, first-run preview, import summary banner).
- **Per-library import settings**: override auto-classification (bookType) and thickness threshold per library ("follow the StackNest default" / custom). New "Import" tab in library settings.

**Faster / self-updating remote viewing**
- **Persistent on-disk cache for the remote reader**: cache remote pages / covers to disk (LRU + visible-protection + TTL). **The cache survives reconnect / restart.** Manage size / retention / usage / clear under Settings ▸ "Remote cache".
- **Web-parity prefetch + whole-book prefetch**: reworked prefetch to forward-priority + skip stride, plus a **whole-book prefetch (tier 3)** toggle (off by default) that caches an entire book while idle.
- **Cache coverage bar**: the remote viewer's progress bar visualizes the pages already in the L2 cache as a subtle band.
- **Server-tracking cover cache (G4c)**: covers are version-keyed by a server token, so a remote viewing client **picks up a server-side cover change on list reload / reconnect** (no manual cache clear). The host app reflects remote cover changes without reopening.

**Covers**
- **External image as cover (local G4a / remote G4b)**: set any external image as a book's cover by **dragging & dropping onto the detail-pane cover** (or the "Set External Image as Cover…" menu → crop). **Appearance only; the archive itself is unchanged.** Also available from a native remote client with an RW token (new server `PUT /books/:id/cover-image`).

**Remote editing & web**
- **Rating / unread editable even with an R token**: as shared evaluation / viewing state, a read-only token can still change rating and unread (synced to the server).
- **Server-synced label customization (remote)**: remote detail / facets / stamps reflect server-synced custom labels; RW tokens can edit labels.
- **Web reader end-of-volume nav + PWA**: end-of-volume dialog (next volume / first page / close), plus favicon / apple-touch-icon / PWA manifest.
- **Startup options**: "reopen last-open libraries" now **restores all windows**, and an option to **auto-start remote sharing** at launch (behind the copyright-consent gate).

**Remote parity wrap-up (G12b)**
- **Watch-folder tab + subfolder-mode fix**: watch-folder editing in the remote settings sheet now lives in the "Import" tab. Fixed a bug where the subfolder import mode (subfolderMode) was lost on save.
- **Admin maintenance with progress**: metadata completion and cover compression can now be run remotely as background jobs with a progress indicator.
- **Remote undo / redo (⌘Z / ⌘⇧Z)**: undo and redo metadata edits and deletions from a remote client.
- **Remote-editable naming-format presets**: add / edit / delete naming presets remotely (for capable tiers).
- **Bulk re-import of existing watch-folder contents**: "also import existing files" re-imports files that were already present before watching started.

**Built-in viewer stabilization (G15)**
- **Prevent duplicate viewer windows for the same book**: reworked instance management (local, offline, and remote) so rapidly reopening the same book — even mid-load — never opens it in more than one window. Added an "**Allow multiple viewer windows**" setting (off by default: opening another book reuses the existing viewer window; on: each book opens in its own window).
- **Remote grid cover placeholder**: books without a cover no longer spin indefinitely in the grid — they now show the no-cover icon immediately.
- **Category-specific messages for unsupported formats**: opening a video / document the built-in viewer doesn't support now shows a category-specific message instead of a generic error.

**Web reader feel (G17 / G20)**
- **Drag to turn pages**: the page tracks your finger or trackpad 1:1, and the target page is settled by momentum when you let go. Rubber-band resistance at the ends, with haptic feedback on commit.
- **Spatial navigation**: list → book → reader transitions slide, and going back returns you to the list **with your scroll position and filters intact**.
- **Translucent materials and press feedback**: applied to the top bar and similar chrome, honoring the Reduce Motion, Reduce Transparency, and Increase Contrast accessibility settings.

**Import (G9b)**
- **Three subfolder import modes**: choose per watch folder whether to ignore subfolders, treat each subfolder as a single book, or descend into them and import the files inside individually.

**Covers (G21)**
- **Per-book cover regeneration**: rebuilding covers was previously a whole-library job only; you can now do it one book at a time. **Relinking also refreshes the cover and page count automatically.**

**Remote operation (G22)**
- **Progress and cancellation for remote deletes**: deleting several books remotely now shows a progress bar and can be stopped partway (cancelling stops the remaining unprocessed items).

**Book file damage check (G27 / G29)**
- **File damage check**: inspects whether your archives are still intact. File ▸ "ファイルの破損チェック…" opens a dedicated window offering three modes — scan unchecked, rescan everything, recheck damaged only. Results are recorded per book, and books that **were fine last time but are damaged now are listed first**.
- Two levels. The **quick check** looks at whether the file exists, its size, and whether it opens. The **full (CRC) check** reads every entry and verifies its CRC, which is conclusive but can take hours to tens of hours on a large library — it can be **interrupted at any time, and results so far are kept**.
- Covers `.zip` / `.cbz` / `.rar` / `.cbr` / `.7z` and single images. Folders, videos and PDF/EPUB carry no CRC and are recorded as out of scope.
- **Works over a remote connection too** (G29): the same window opens against a remote library from another Mac, for viewing, starting and cancelling scans. Because the job can run for many hours, **starting one requires an admin token** — the menu item is enabled only when the library is unlocked and the connection is admin.
- **Available from the CLI and MCP**: `stacknest-cli integrity scan / status / list / full-scan / job-status / cancel`.
- The window is independent, so a running scan blocks neither other work nor quitting the app.

### Changed
- **Unified to share tokens**: the old "access / edit token" UI is folded into the share-token list; user-facing wording standardized to "share token".
- **Local-access settings moved to app settings**: the local-control (CLI / MCP) settings moved out of the sharing window into an app-settings tab, renamed "Local access".
- **Settings tabs reorganized**: General / Import / Display / Viewer keys (the Import tab merges auto-classification and watch folders).
- **Copyright warning before sharing**: shown (suppressible) before the server starts.
- Wording "remote / offline viewer" → "**remote / offline browser**".
- **Parallelized infinite-scroll live sync**: the remote browser now fetches catch-up pages in parallel, improving perceived responsiveness.
- **Built-in viewer rendering tuned per CPU architecture (G18 / G19)**: on Apple Silicon, images are kept at full resolution and decoded lazily (the GPU downscales at draw time); on Intel, they are downscaled on a background thread. **No single strategy works for both**, so the build adapts. This fixes both pages that would not advance at all on Intel and the slowdown that appeared a few pages in on Apple Silicon.
- **Single-pass archive reads (G18 / G19)**: instead of reopening the archive and scanning from the start for every page, the reader now keeps it open and moves forward through it. The benefit grows with page count.
- **Faster remote page cache (G17)**: reworked how the cache database writes, and access times are now updated in batches.
- **Unified viewer terminology (G17)**: cleaned up inconsistent wording in 118 places.

- **Renamed two menu items that were both called "整合性チェック"** (G29). The File menu is now **"ファイルの破損チェック…"** (inspects the contents of your book archives) and the library settings button is **"データベースを検査"** (inspects the library's own database). The name now says what is being inspected.
- Reason strings for damaged entries are shown in Japanese (G31). Names of the files that were damaged are shown unchanged.

### Fixed
- **Stale remote covers**: after replacing a cover remotely, the editing detail pane or another viewing client could keep showing the old cover — fixed (bypass the cover fetch's HTTP cache [`immutable`] on replace / version-key the cover cache by server token / host reflects per-book).
- **Reopened closed windows on startup restore** — fixed by switching to an incremental `NSWindow.willClose` scheme (independent of termination hooks).
- **Duplicate delete-confirmation across multiple windows** — fixed an existing bug with a notification focus guard.
- **Token invalidation**: regenerate / revoke now invalidates old tokens; fixed tokens reappearing after deleting all tokens (default grants synced to the current token, one-time migration marker).
- **EXIF orientation** now applied to the built-in viewer / thumbnails; warning for missing watch paths; automatic port re-pick on conflict.
- **Security**: CLI passwords read from stdin (no argv exposure); MCP `add` argument-smuggling guard (`--`); local endpoint Web UI removed (API-only).
- **Remote undo no longer overwrites concurrent edits**: undoing a metadata edit now restores the correct pre-edit value instead of clobbering another client's concurrent change.
- **Restoring a trashed book now restores the file too**: undoing (⌘Z) a remote delete restores the file from Trash to its original location, not just the catalog entry.
- **Suppressed duplicate windows after volume navigation**: fixed the built-in viewer occasionally reopening the same book in a second window right after advancing a volume.
- **List now scrolls to the top when filtering**: fixed the list staying at the old scrolled-down position when searching/filtering after scrolling far down (position is still preserved for post-edit and live-sync updates).
- **Security**: closed a path where the remote restore operation could be abused to move arbitrary files.
- Aligned the delete-confirmation dialog wording to reflect that the action can be undone with ⌘Z (including remote deletes).
- Fixed empty (unset) tag fields not clearing back to empty on undo (⌘Z) after typing a value.

**Relinking & covers (G4d / G21 / G22)**
- **Fixed pages becoming unopenable after a relink**: for books backed by a folder, stale file information kept being used, so **the table of contents would report "6 pages" while the later pages returned 404**.
- **Fixed covers and page counts staying stale after a relink** — regeneration now runs automatically.
- **Fixed the list keeping the old cover after a cover swap** (both external-to-external replacement and reverting to the automatic cover).
- **Fixed inconsistent state when an external cover went missing**: after falling back to the automatic cover, the book was still flagged internally as externally covered, which left "Regenerate cover" unavailable.
- **Fixed the cover-compression job skipping single-image books.**

**Remote & web (G20 / G21)**
- **Fixed the web top bar scrolling away** instead of staying pinned.
- **Fixed the list jumping back to the top** when returning from the reader on the web (position is kept for 10 minutes, and it follows deep positions in an infinite-scrolling list).
- **Fixed a horizontal scrollbar appearing with classic (always-visible) scrollbars** — the scrollbar width is now measured and subtracted.
- **Fixed the first page being paired in web spread mode**; the cover is now shown alone, matching the app.
- **Fixed a red error appearing every time a read-only token toggled single / spread view** — a permission failure to persist the preference is no longer surfaced (the view still toggles as before).
- **Fixed "server error -1" when deleting several books remotely** (the deletes were actually succeeding).
- **Fixed local-only menu items appearing enabled** while connected remotely with an admin token.

**Server (G4d / G21)**
- **Fixed browsers serving stale pages from cache**: the server now validates the page version and refuses to let a mismatched response be stored.
- **Fixed a transient network-storage hiccup forcing a whole-library re-download** — stored file information is used as a fallback when a stat fails.
- **Leftover server temp files from a forced quit** are now swept at startup once they are older than 24 hours.
- **Fixed empty or still-copying folders being imported as zero-page books.**

### Security

Fixed vulnerabilities in the server and remote connections. All of them **matter if you have handed a share token to someone else**. Exploitation details are deliberately omitted.

- **Fixed a read-only token being able to read arbitrary files outside the shared folders** (the relink target path was not validated). Paths are now resolved to their real location before the check, so a symlink inside an allowed folder pointing outside it cannot slip through either.
- **Fixed being able to grant permissions or a library scope broader than your own** when creating or updating a share token (escalation is now rejected).
- **Fixed a scope-limited token being able to list the share tokens of other libraries.**
- **Fixed "resume reading" bypassing the lock on a locked library** (both local and remote; unlocking is required again after the window is closed).
- **Fixed unlimited unlock password attempts** (excessive attempts now trigger a lockout). Unlock attempts against libraries outside the token's scope are also rejected.
- **Fixed a crafted archive being able to exhaust memory** (extraction size is now capped).
- **Fixed a page-number value being able to crash the server.**
- **Fixed offline downloads trusting the server-supplied destination path** — it is now validated.
- **Stopped following HTTP redirects on remote connections**, preventing credentials from being forwarded.
- **Reduced unnecessary exposure of the share token** when copying it.
- **Added a response-size cap** on the client so an oversized response cannot exhaust memory.
- **Fixed removing a library lock requiring the current password while changing it did not** (G27a). Left unlocked and unattended, a third party could overwrite the password and take the library over. **When a lock already exists, both changing and removing it now require the current password** (setting one where none exists is unchanged). The HTTP routes follow the same rule; previously they were gated only by admin, looser than the GUI.
- **Fixed lock changes verifying the current password and then writing unconditionally** (G27a). Nothing tied the write to the value that had been verified, so a stale write could land on top of a legitimate concurrent change. The write now happens only if the value still matches what was verified.
- Sort column names are now validated against an internal allowlist.

## [0.11.0] - Unreleased — Remote sharing / native client / offline / remote editing (Phase 4.2)

> Distributed as prereleases: `v0.11.0-rc.1` (2026-06-14, Phase 4.2b = viewing / offline foundation) and `v0.11.0-rc.2` (2026-06-21, Phase 4.2c = parity & remote editing).

### Added
- **Native remote client** (4.2b-1b-2b): connect from StackNest on another Mac to a sharing server and full-browse via sidebar / facets / filters / grid / list / detail pane plus the built-in viewer; reading progress synced to the server. Adds server `/shelves`, `/facets`, `/books/:id/detail`, and `/books` with `scope+filter+browse`.
- **Offline download** (4.2b-2): save remote books locally (`OfflineStore` + `index.json`) and browse / read them **without a connection** (resume). Launch from the title screen / File menu "Offline (downloaded)".
- **Batch download / delete** (4.2b-5, 4.2c-3): ⌘ / Shift multi-select on remote / offline for batch download / delete (unified on native multi-select).
- **Remote / offline volume navigation** (4.2b-4, 4.2b-6): previous / next volume in the built-in viewer works on remote (adjacent-volume stream, may be un-downloaded) and offline (consecutive volumes). In-progress volumes offer "continue / from start".
- **Remote search** (4.2c-3): toolbar search (live filter + 300 ms debounce + clear).
- **Remote editing (RW token)** (4.2c-6a, 4.2c-6b): edit in the detail pane — single / multi-select batch metadata edits (progress N/M + cancel), stamp tagging / definition editing, **cover page selection / crop editing**, and reading-direction changes. Stamp definitions sync via a server-resident canonical store; covers regenerate the thumbnail server-side.
- **Remote browser-state persistence** (4.2c-7): facets / sort / grid / filters / sidebar saved per (server, library) in UserDefaults (not propagated across libraries).
- **keywordC as a full column** (4.2c-6c): added to local / remote list columns and sort (incl. current-value display in remote multi-select editing).

### Changed
- **Remote grid brought to local parity** (4.2c-4): ⌘ / Shift multi-select, size slider, right-click sort, and toolbar layout unified with local. Local "series" sort is now a two-level series→volume sort.
- **Dual-sync of remote viewer progress** (4.2c-5): write-sync progress both ways between remote (downloaded) and offline, resolving to the max page on open.
- Updated README (JA / EN) and the in-app Help to document remote sharing / client / offline / editing (RW editing supported).

### Fixed
- Many remote / offline UX fixes (single-click list selection, fixed detail-pane width, cancel / progress / selection-rewind during downloads, viewer resume, "last read" column updates, web search firing during IME composition, etc.).
- Fixed remote grid keeping the old cover after a cover swap, and the remote grid not applying crop (added `coverVersion` / `coverCropRectJSON` to the list DTO).
- Security: hide `path` from server responses (prevent leakage), hide "Reveal in Finder" in read-only mode, and allowlist facet / browse column identifiers (SQL injection mitigation).

## [0.10.0] - 2026-06-08 — Copy file name & release hardening (B24)

### Added
- **Right-click "Copy file name" (B24)**: Added to the grid/list right-click menu. Copies the extensionless file name to the clipboard (enabled for single selection only; grayed out for multi-selection / path-less items).

### Changed
- Releases are now published as full releases (no longer prerelease).
- Updated install instructions for **macOS 15 Sequoia and later Gatekeeper behavior** ("right-click → Open" was removed → allow via System Settings "Security" → "Open Anyway", or strip quarantine with `xattr`).

## [0.9.0] - 2026-06-07 — Library safety & DB repair (Phase 2.8 / 2.9)

### Added
- **DB preventive safety (B22)**: On closing any session that made edits, a generational backup is taken automatically into `Backups/` inside the bundle (SQLite Online Backup API; view-only/no-edit sessions are skipped). The number of generations to keep is per-library configurable from 1–20 (default 5).
- **Integrity check (B22)**: On opening a library, `PRAGMA quick_check` runs; if corruption is detected it offers "Restore from the latest healthy backup?". Settings gain manual integrity-check / back-up-now / reveal-backups-folder buttons.
- **In-app DB repair `.recover` (B23)**: When restoring from a backup isn't possible, "Try repair with .recover" runs the system `sqlite3 .recover` to salvage what it can. It reports how many books were recovered and, if healthy, swaps it in and opens (the corrupt originals are kept as `library.corrupt-*` / `library.prerecover-*`).
- **Relink missing files (A19)**: Re-link books whose underlying file/folder moved. Right-click "Reassign file…" (immediate) and the menu "Detect broken links…" (per-item list + folder-wide remap).
- **Recovery guide**: Added `docs/recovery-guide.md` (manual `sqlite3 .recover` steps and an explanation of the retained files).

### Fixed
- **NFC normalization**: Fixed a bug where series/titles derived from macOS filenames (NFD) were treated as different strings from typed/imported ones (NFC), splitting browse facets and missing filter matches. Text is now NFC-normalized on write, and existing data is backfilled by migration v16.

## [0.8.0] - 2026-06-06 — Polish & performance (Phase 2.7)

### Added
- **Duplicate detection (A20 / B11)**: Detect same-content books in different directories by SHA-256 byte match (plus series+volume match). Resolution sheet (remove catalog entry only / also move file to Trash / ignore group).
- **Label customization (A22 / A23)**: Rename content fields and bookType display names per library, reflected consistently everywhere (column headers, sort, detail, filters, stamps, browse, smart shelves).
- **Viewer key-rebinding UI**: Freely reassign every viewer action key in the Settings "Keys" tab (conflicts rejected; help auto-generated).
- **Multiple naming-format presets (B6)**: Save several naming formats and pick one at rename time.
- **Distribution**: Started releasing ad-hoc-signed Universal builds via CI (GitHub Actions) — the first tagged release.

### Changed
- **Sort performance optimization (B9)**: DSU + ICU sort key (`ucol_getSortKey`) speeds up sorting for large libraries (notably improves perceived startup at a realistic 5,000-item scale).

---

## Before 0.8.0 (phase-based, untagged)

Development history prior to tagged releases, by phase (**newest first**). Detailed specs live in the planning repo; the README "Roadmap" is the summary.
(Early-phase dates are based on the planning repo's final smoke / decision logs. 2.2 has no standalone completion record; its 2026-05-03 to 05-07 range is inferred from the related spec through the next phase's smoke.)

### Phase 2.6g — 2026-06-04 — Keychain-free biometric lock
- armedHash approach removes Keychain access from the unlock path (fixes the repeated prompt; no plaintext stored).

### Phase 2.6f — 2026-06-04 — Docs & in-app help
- README (JA/EN) / CONTRIBUTING polish; Help menu turned into an in-app help page.

### Phase 2.6e — 2026-06-04 — Rebrand & de-identify
- Identifier cleanup (`app.shelfsmith.stacknest`) and GitHub migration (`shelfsmith`).

### Phase 2.6d — 2026-06-04 — Safety & cleanup
- Lock file to prevent simultaneous multi-Mac opening + legacy-name cleanup + in-app Help / About.

### Phase 2.6c — 2026-06-03 — First-run wizard
- Built-in vs external viewer, built-in initial settings, first library creation, re-show from Settings.

### Phase 2.6b-2 — 2026-06-02 — Built-in viewer extensions
- Two-page spread, per-book page direction, slideshow auto-advance, resume reading, end-of-book behavior (next volume / loop), open-in-full-screen, HEIC/HEIF/TIFF/AVIF support.

### Phase 2.6b — 2026-06-01 — Built-in viewer core
- Dedicated window, full-screen, fit / zoom / pan, paging; PDF / archive / folder / single image.

### Phase 2.6a — 2026-05-31 — Smart shelves MVP
- Rule-based collections (rule list, dynamic evaluation, AND-combined with facets/FTS).

### Phase 2.5k — 2026-05-29 — Keyboard navigation
- Grid / list arrow movement, range extension, Enter to open, unified Home/End/PageUp/Down.

### Phase 2.5g–2.5i — 2026-05-28 — Auto-classify, cover pipeline, PDF (v0.6.5)
- bookType auto-classification made configurable (new imports only, threshold, with manual relabel).
- Cover crop UI (wide covers, tall-cover normalization) + cover compression (downsample on save, regenerate all covers).
- PDF cover import & PDF page-count detection (incl. PDFs inside zips); adding single image/PDF/movie/text.

### Phase 2.5f — 2026-05-27 — "Recently opened libraries" path consolidation
- Consolidated the update path to one place (history updates on fixed-library launch / Finder double-click too).

### Phase 2.5e — 2026-05-27 — Per-extension external helpers
- Per-extension helper mapping / separate slideshow & zip helpers / pass folder to external helper.

### Phase 2.5 (core) — 2026-05-24 — Multi-library & file operations
- Multiple libraries at arbitrary locations (Cmd+O, recents list, macOS tabs), per-library password lock + Touch ID, image-folder books (no zip), file move / rename (bidirectional tokens, preview), filename-parser fix, series + volume split (migration v10), cover editing (D&D + page pick from zip), delete safety (Undo), detail-pane Tab navigation.

### Phase 2.4 — 2026-05-09 — Editing & filters
- Detail-pane editing (tag dropdowns, memo, bookType), three toolbar filters (unseen / rating / bookType), facet filter columns (browse), FTS5 (trigram) full-text search, stamp view, tag "→" jump.

### Phase 2.3 — 2026-05-07 — Browser core
- Sidebar (library / favorites / recent), manual shelves, detail pane (display), incremental search, list view, rating / unseen / bookType (menu + shortcuts), drag-and-drop to favorites.

### Phase 2.2 — 2026-05-03 to 05-07 — Display basics
- Grid / icon view, thumbnail generation, archive reading (zip/cbz/cbr/7z), external viewer selection.

### Phase 2.1 — 2026-05-02 — Compatible importer (the initial foundation)
- A CLI importer that parses Stackroom's library XML into SQLite (GRDB). Established the data model (title / author / genre / keywords / relation / memo / rating / unseen / page count / cover / bookType).

[0.10.0]: https://github.com/shelfsmith/stacknest/releases/tag/v0.10.0
[0.9.0]: https://github.com/shelfsmith/stacknest/releases/tag/v0.9.0
[0.8.0]: https://github.com/shelfsmith/stacknest/releases/tag/v0.8.0
