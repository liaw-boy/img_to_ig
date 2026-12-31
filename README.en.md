<div align="center">

<img src="docs/icon.png" width="128" height="128" alt="img_to_ig icon">

# img_to_ig

**Publish photos to your own Instagram professional account with the official API**

Pick photos, set their order, write captions and check a preview before anything goes out. A Mac app and a Python command-line tool.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000)
![Python 3.11+](https://img.shields.io/badge/Python-3.11%2B-3776AB)
![MIT](https://img.shields.io/badge/licence-MIT-blue)

[Download](https://github.com/liaw-boy/img_to_ig/releases/latest) ·
[Install](#install-the-mac-app) ·
[Setup](#one-time-setup) ·
[How to use](#using-the-mac-app) ·
[What the API allows](#what-the-api-allows) ·
[Privacy](#privacy-and-security) ·
[Updates and going back](#updates-and-going-back) ·
[繁體中文](README.md)

<img src="docs/images/select.png" width="820" alt="The first step in img_to_ig: four publishing steps on the left, four selected and numbered sample photos on the right">

(The account, photos and numbers in the picture are made up. The interface is in Traditional Chinese.)

</div>

> [!WARNING]
> **Publishing from start to finish with a real Instagram account has not been confirmed.** Only some steps have reached Instagram; the rest is covered by automated tests with fake responses.
> People tags, alt text and collaborators follow the official documentation, but Instagram login may not support all of them. Start with **one** photo and check the preview. See [Known limits](#known-limits).

> Instagram is a trademark of Meta Platforms, Inc. img_to_ig is not connected with or endorsed by Meta.

---

## What it is

| | **Mac app** | **Command line `igpub`** |
|---|---|---|
| For | Most people | Scripts and scheduled jobs |
| Extra fields | Alt text, people tags, collaborators, AI label | Captions, single and multi-photo posts |
| Updates | In the app | By hand |
| Built with | SwiftUI, no third-party packages | Python standard library only |

**Everyone uses their own Meta app and their own storage.** There is no server in between, no account system, and no data is collected.

The Instagram API does not accept files from your computer. It fetches photos from a public address, so img_to_ig uploads them to your own S3-compatible storage (such as Cloudflare R2) under a random name with a short-lived link, then deletes them after publishing.

## Install the Mac app

You need macOS 14 or later on a Mac with Apple silicon.

1. Download `img_to_ig-VERSION.dmg` from [Releases](https://github.com/liaw-boy/img_to_ig/releases/latest) and drag the app into Applications. Do not run it from the dmg or from Downloads, or updates cannot replace it.
2. macOS blocks the first launch because the app is not notarized by Apple.
   - **macOS 15 or later**: press Done, then go to System Settings > Privacy & Security and press Open Anyway near the bottom.
   - **macOS 14**: right-click the app, choose Open, then press Open again.

To check that the app was signed by this project:

```sh
codesign -dr - /Applications/img_to_ig.app
# designated => identifier "app.imgtoig.mac" and certificate leaf = H"067394e9092297c2c4cd1a718d7aac018d2c3c37"
```

If the value after `certificate leaf` differs, do not open the app, and please report it.

## One-time setup

The app has a setup wizard that explains and checks each part. You enter all keys yourself and they are kept in the Mac Keychain. **Never give a token or key to anyone.**

1. **Instagram**: switch the account to a business or creator account.
2. **Meta app**: register at [developers.facebook.com](https://developers.facebook.com) and create an app with the use case for managing Instagram messages and content. Its name must not contain IG, Insta, Gram or FB. Add your account as an Instagram tester, accept the invitation in Instagram, then generate a token that may access and publish content. The token lasts about 60 days, and the app reminds you to renew it.
3. **Storage**: create a private bucket and an API token that can read and write objects in that bucket only. Cloudflare R2 asks for a payment method, but has a free allowance.

> [!CAUTION]
> **Do not press the button that adds the app to App Review** in the Meta dashboard. It makes the account a tech provider permanently.

## Using the Mac app

| Step | What you do |
|---|---|
| **1. Choose photos** | Drop in JPEGs or a folder. A `.txt` with the same name becomes the caption. The order you click is the order they are published. Choose single (one post each) or multiple (one post with 2 to 10 photos) |
| **2. Order** | Drag a photo onto another to swap places. The first photo of a multi-photo post is its cover |
| **3. Edit** | A live preview on the left; caption, collaborators, AI label, alt text and people tags on the right |
| **4. Publish** | A last look at the posts and at your profile grid. You confirm once more before anything is sent |

> [!WARNING]
> A post is public at once and **the app cannot take it back**. You can only delete it in Instagram.

- Photos start uploading to your own storage when you go to step 2. They are deleted after publishing or when you untick them. Leftovers are cleared the next time you upload.
- Photos are sent unchanged by default. Instagram's limit is 8 MB; you can turn on automatic shrinking in Settings.
- Published photos are remembered by a hash of the file, so the same photo is not ticked again. Publishing stops when that list cannot be read or written.
- A photo is noted as unconfirmed just before it is sent, so a crash or a lost connection does not lead to a second post. If the app cannot find out whether the post went out, it stops: **look in Instagram first**, and tick the photo again only if the post is not there.

## Using the command line

Needs Python 3.11 or later. The `python3` that comes with macOS is often 3.9, so name the version.

```sh
cp config.example.toml config.toml          # fill in user id, endpoint and bucket
python3.12 -m igpub check                                   # check settings, token, account and quota
python3.12 -m igpub publish ~/Pictures/out --dry-run        # list what would be published, offline
python3.12 -m igpub publish ~/Pictures/out                  # publish the JPEGs not published yet
python3.12 -m igpub publish 1.jpg 2.jpg 3.jpg --carousel --caption "Several photos"
```

If the connection drops while publishing and the result cannot be confirmed, the photo counts as published and the run stops. Look in Instagram first; if the post is not there, publish that one file again with `--again`. That option skips the check of the published list, so do not use it on a whole folder.

Keys come from environment variables or the macOS Keychain, never from the settings file:

```sh
security add-generic-password -s img_to_ig -a access_token -w      # asks for the value
security add-generic-password -s img_to_ig -a s3_access_key -w
security add-generic-password -s img_to_ig -a s3_secret_key -w
```

## What the API allows

Based on Meta's documentation as of October 2026, using Instagram login (no Facebook page needed).

| | |
|---|---|
| Works in this app | Single photos, posts with up to 10 photos, captions, hashtags, mentions, 24-hour quota, token renewal |
| Built, not confirmed with a real account | Alt text, people tags, collaborators, AI label |
| Possible, not built | Stories, videos and Reels, turning comments off, reading post data |
| Not possible this way | Location tags, product tags, paid partnership labels, deleting posts, editing captions, scheduling |

Photos must be JPEG with a ratio from 4:5 to 1.91:1. In a multi-photo post, all photos are cropped to the ratio of the first.

## Privacy and security

| Data | Where it is |
|---|---|
| Instagram token, storage keys | Mac Keychain, service `img_to_ig` |
| Settings | `~/Library/Application Support/img_to_ig/config.json` |
| List of published photos (hash, post id, file name) | `~/.img_to_ig/published.json` |
| Photos | Your own storage, only until they are published or cleared |

The app connects to `graph.instagram.com`, your own storage, and GitHub for updates. The token is only sent to Instagram. There are no analytics. Settings has a button that removes the keychain item, settings and preferences. The list of published photos is **kept by default** so that nothing is published twice; tick the option to clear it as well if you want it gone.

An update is installed only if it is newer, comes from GitHub, matches its SHA-256 and carries the same signing identity as the app you have. Report security problems as described in [SECURITY.md](SECURITY.md).

## Updates and going back

- **Update**: the app checks at most once a day and installs a new version when you press update. For the command line, use `git pull`.
- **What changed**: see [CHANGELOG.md](CHANGELOG.md) (in Traditional Chinese) and the notes of each version on [Releases](https://github.com/liaw-boy/img_to_ig/releases).
- **Go back**: the built-in update only moves forward. Quit the app, download the older version from Releases and replace the app in Applications. Versions from 0.2.1 have a dmg; 0.1.0 and 0.2.0 only have a zip, which you unzip first. To stay there, turn off automatic checks in Settings. For the command line, use a tag, for example `git checkout v0.2.1`.
- **Before changing versions**: copy `~/.img_to_ig/published.json` so you can restore the list of published photos.

## Known limits

- Publishing from start to finish with a real account has not been confirmed.
- If 0.2.2 or older cannot read its list of published photos because the file is damaged, it starts an empty list, so a photo could be published twice. From 0.2.3 on, publishing stops and the app says so.
- `@mentions` in captions were once refused by Instagram when publishing a multi-photo post. The cause is not known yet.
- The app is signed with a self-made certificate. If it is ever lost or replaced, everyone has to install by hand once.
- The preview is an estimate. What Instagram shows is what counts.

## Build and test

```sh
cd IGPubApp
./scripts/verify.sh        # Python and Swift tests, build, secret scan, signature check, launch test
./scripts/build_app.sh     # make build/img_to_ig.app
```

```sh
python3.12 -m unittest discover -s tests -t .     # Python tests, from the repository root
```

If you publish your own version, sign it with your own certificate and change `UpdateChecker.repo` in `IGPubApp/Sources/IGPubCore/Updater.swift` to your repository.

## Licence

[MIT](LICENSE). The names and logos of Instagram, Meta and Cloudflare belong to their owners.
