---
name: burrito-upload
description: Upload images, videos, PDFs or lotties to ImageKit through Burrito and get back CDN links. Use when the user asks to upload, host or "put on ImageKit" local files, or needs an ImageKit URL for a file Claude just made (an exported image, a fixed lottie). Burrito web-optimizes first (WebP/WebM/PDF), applies web-safe names, never overwrites a live file, and records the upload in Burrito's Recent Uploads menu.
---

# Upload to ImageKit with Burrito

```bash
/Applications/Burrito.app/Contents/MacOS/Burrito upload FILE… [--folder PATH] [--as-is] [--json]
```

- `--folder PATH`: the ImageKit folder, e.g. `/assets/burrito-uploads/cat-tiles`. It is created if missing. Without it, Burrito uses the folder set in its Settings.
- `--as-is`: upload the files byte-for-byte, with no optimization. Use it when the user wants the exact file (a PNG master, a GIF), or when a file was already optimized.
- `--json`: prints `{"uploads":[{"file","link"}],"failures":[{"file","error"}]}`. Use it whenever there's more than one file, so each link maps back to its file.
- Without `--json`, it prints one link per line on stdout and any failures on stderr. The exit code is 1 if any file failed, and 64 for bad arguments or a missing key.

## What happens to each file

| Input | Uploaded as |
|---|---|
| Images | WebP |
| Video | WebM |
| PDF | Compressed PDF |
| `.json`, `.lottie` | As-is |

- With web-safe names on (the default for this user), `Mac & Cheese (GGN).png` is uploaded as `mac-and-cheese-ggn.webp`.
- A taken name becomes `name-2`, `name-3`. Nothing on ImageKit is ever replaced or deleted.
- Optimized copies are written to a temporary folder and removed afterwards. Nothing is left in the repo.

## Rules

1. **Upload only what the user asked for.** It goes to the Swish production CDN.
   - Before uploading, check the file list and folder with the user, unless they named both.
   - Never upload secrets, credentials or files from outside the task.
2. **Folders:** reuse the folder the user names. Otherwise use a sub-folder of `/assets/burrito-uploads/` named for the task, e.g. `/assets/burrito-uploads/freebie-hm`.
3. **Lotties:** run lottie-check first if it's installed (`~/lottie-check/lottie-check FILE`). Upload only files that pass, unless the user says otherwise.
4. **After uploading,** give the user the links, one per file. If a name was numbered (`-2`), say so, because the link differs from the file name.
5. **If it fails:**
   - "No ImageKit key": ask the user to add one in Burrito → Settings → ImageKit. Never ask them to paste the key into chat.
   - A file failed to optimize: offer to retry that file with `--as-is`.
   - Any other error: show the error text from stderr or the JSON.

## Example

```bash
/Applications/Burrito.app/Contents/MacOS/Burrito upload ~/Desktop/tiles/*.png --folder /assets/burrito-uploads/cat-tiles --json
```
