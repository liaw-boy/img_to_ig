---
name: verify
description: 提交前或回報完成前，確認 igpub 指令與 Mac App 核心的改動真的能用：用假的 Instagram 實際發佈一次，再自動跑重複執行、中途被關掉、對方回錯誤。不會真的發文。只改文件時跳過。
---

# 驗證 img_to_ig

## 絕對不可以為了驗證而執行

這些會真的發文、連 Instagram、讀鑰匙圈，或動到真實的發佈紀錄：

- `igpub publish`，包含 `--dry-run`：沒設 `IGPUB_STATE` 時，`--dry-run` 也會搬走舊的發佈紀錄。一律改用下面的 `rehearse.py`
- `igpub check`、任何 `security` 指令
- `IGPubApp/scripts/release.sh`、`gh release`、推 tag
- `IGPubApp/scripts/verify.sh` 與 `build_app.sh`：會用登入鑰匙圈裡的憑證簽章，並以真實的偏好設定開啟 App。只由使用者自己跑
- 開啟 App 按「發佈」或「測試連線」

`rehearse.py` 跑的是真正的 `igpub`，但 Instagram 與儲存空間是假的，連線和開子程序都擋掉，密鑰是假值，紀錄放暫存資料夾。改了對外連線的寫法時，先確認它還擋得住。

任何一步失敗：找出原因、修好、從頭再跑。不放寬測試，不重跑到過為止。

## 每次提交前（約 1 分鐘；有改 Swift 再加 1–3 分鐘）

都在專案根目錄跑，指令用 `python3.12`（跟 CI 一樣）。

1. Python 測試，要看到 `OK`。一定要換掉 `HOME`：測試會跑到搬移舊紀錄的程式，用真的家目錄可能把真的紀錄搬走。

```sh
HOME="$(mktemp -d)" /usr/sbin/taskpolicy -c background nice -n 15 timeout 900 python3.12 -B -m unittest discover -s tests -t .
```

2. 弄壞它，最後要印 `ALL PASS`：

```sh
timeout 120 python3.12 -B .claude/skills/verify/rehearse.py break
```

它檢查：每張照片配到自己的文案、輪播只發一則、順序與格式正確、發佈前有等容器處理好、同一批跑兩次只發一次、預覽什麼都不送、第二張失敗後重跑只補第二張、發佈前被強制關掉再跑只發一次、對方回 400 或網頁時停下並刪掉暫存照片、紀錄檔壞掉就不發、假的 JPEG。

`KNOWN RISK` 兩行是現有的限制，不算通過：對方已發佈、程式還沒記下來就中斷，重跑會再發一次。有改到這一段就看次數有沒有變，回報時照實寫。

3. 親手用一次：建一張虛構照片，先預覽、再發佈、再發佈一次。

```sh
T=$(mktemp -d); mkdir "$T/photos"; printf '\377\330\377\340fake\377\331' > "$T/photos/a.jpg"; printf '測試文案' > "$T/photos/a.txt"
for extra in --dry-run --caption=測試 --caption=測試; do timeout 60 python3.12 -B .claude/skills/verify/rehearse.py --home "$T" publish "$T/photos" "$extra"; done; cat "$T/calls.log" "$T/published.json"
```

依序要看到 `dry run: 1 photo(s)`、`published a.jpg`、`already published`；`calls.log` 只有一次 `publish`，它的 `creation_id` 就是 `create` 那行的 `id`，`create` 的 `caption` 是 `測試`（`--caption` 優先於 `a.txt`）；`published.json` 有一筆。再把這次改到的參數或情況照樣試一次。

4. 有改 `IGPubApp/` 時，跑 Swift 測試（網路是假的，檔案都在暫存資料夾），要看到 `with 0 failures`：

```sh
S=$(mktemp -d); /usr/sbin/taskpolicy -c background nice -n 15 timeout 900 swift test --package-path IGPubApp --scratch-path "$S"
```

## 發版前

上面四步全做，再編譯正式版：

```sh
S=$(mktemp -d); /usr/sbin/taskpolicy -c background nice -n 15 timeout 900 swift build -c release --package-path IGPubApp --scratch-path "$S"
```

App 的畫面、簽章、打包不在這裡驗證：App 固定用真實的偏好設定與鑰匙圈，沒有隔離的方法。請使用者自己跑 `IGPubApp/scripts/verify.sh`。

## 回報

寫出跑了哪些步驟、各看到什麼（測試幾項、發佈幾次），沒跑的寫原因。一定要寫「未驗證真實送出」與「App 畫面未驗證」：Instagram 改規則、token 過期、額度用完，這裡都測不到。
