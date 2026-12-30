<div align="center">

<img src="docs/icon.png" width="128" height="128" alt="img_to_ig 圖示">

# img_to_ig

**用 Instagram 官方 API 發佈照片到你自己的專業帳號**

*Publish photos to your own Instagram professional account with the official API: a Mac app (macOS 14 or later) and a Python command-line tool. You need your own Meta app and an S3-compatible storage bucket. The interface is in Traditional Chinese.*

選照片 · 發佈前預覽 · 替代文字 · 標記人 · 合作夥伴 · 單張與多張 · 自動更新

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)
![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white)
![Python 3.11+](https://img.shields.io/badge/Python-3.11%2B-3776AB?logo=python&logoColor=white)
![無第三方套件](https://img.shields.io/badge/第三方套件-無-2ea44f)
![MIT](https://img.shields.io/badge/授權-MIT-blue)

[下載](https://github.com/liaw-boy/img_to_ig/releases/latest) ·
[安裝](#下載與安裝mac-app) ·
[快速開始](#快速開始) ·
[使用方法](#使用-mac-app) ·
[API 能做與不能做](#instagram-api-能做與不能做的事) ·
[隱私與安全](#隱私與安全) ·
[疑難排解](#疑難排解)

<img src="docs/images/select.png" width="820" alt="img_to_ig 的「選擇圖片」步驟：左側是四個發佈步驟，右側是已勾選並編號的四張範例照片">

（畫面中的帳號、照片與數字都是虛構的範例。）

</div>

> [!WARNING]
> **還沒有確認過能用真實的 Instagram 帳號從頭到尾完成發佈。** 目前只有部分步驟實際送到 Instagram 過，其餘靠自動測試（假的網路回應）。
> 標記人、替代文字、合作夥伴等欄位是依官方文件實作，Instagram 登入是否全部支援尚未確認。第一次發佈請先用**一張**照片，並確認預覽內容。
> 詳見〈[已知限制](#已知限制)〉。

> Instagram 是 Meta Platforms, Inc. 的商標。img_to_ig 與 Meta 沒有關係，也未獲其認可。

---

## 它是什麼

兩個工具。設定檔各自獨立（App 在設定精靈裡填，命令列用 `config.toml`），共用的只有鑰匙圈裡的密鑰和已發佈紀錄：

| | **Mac App** | **命令列工具 `igpub`** |
|---|---|---|
| 適合 | 一般使用者 | 想用腳本、排程的人 |
| 介面 | 設定精靈、縮圖選取、整頁預覽 | 指令列 |
| 進階欄位 | 替代文字、標記人、合作夥伴、AI 標示 | 文案、單張、多張 |
| 更新 | App 內自動更新 | 自行更新 |
| 技術 | SwiftUI，無第三方套件 | Python 標準函式庫，無第三方套件 |

**每個人用自己的 Meta App 和自己的儲存空間**，沒有中間伺服器、沒有帳號系統、不蒐集任何資料。

## 下載與安裝（Mac App）

需求：**macOS 14 以上**。

1. 到 [Releases](https://github.com/liaw-boy/img_to_ig/releases/latest) 下載 `img_to_ig-版本號.dmg`，打開後把 `img_to_ig.app` 拖到旁邊的「應用程式」，再退出磁碟。
   （也可以下載 `.zip`，解壓縮後拖進「應用程式」，裡面是同一個 App。）**請不要直接在 dmg 或「下載」資料夾裡執行**，否則自動更新會無法替換 App。
2. **第一次打開會被 macOS 擋下**，因為這個 App 沒有 Apple 公證（公證需要付費的開發者計畫）。
   - **macOS 15 以上**：先按「完成」，再到「系統設定 → 隱私權與安全性」最下方按「仍要打開」。
   - **macOS 14**：在 App 上按右鍵 →「打開」，再按一次「打開」。
3. 之後的更新可以在 App 內完成：選單「img_to_ig → 檢查更新…」。

<details>
<summary><b>下載後請先驗證（建議）</b></summary>

App 用一張固定的自簽憑證簽章。確認你拿到的就是同一個簽章身分：

```sh
codesign -dr - /Applications/img_to_ig.app
# designated => identifier "app.imgtoig.mac" and certificate leaf = H"067394e9092297c2c4cd1a718d7aac018d2c3c37"

shasum -a 256 img_to_ig-版本號.dmg       # 下載 zip 的話改成 .zip；和 Release 頁面同一個檔案的 SHA-256 比對
```

`certificate leaf` 後面那串必須和上面一致，**不一致請不要打開，並回報問題**。
SHA-256 只能證明檔案沒有在下載時損毀；真正證明「是作者簽的」的是這個簽章。

</details>

## 快速開始

1. **完成設定精靈**：建立 Meta App、授權你的 Instagram、設定儲存空間（[事前準備](#事前準備帳號meta-app儲存空間)）。
2. **發佈**：依序完成「選擇圖片 → 排列順序 → 編輯內容 → 發佈」四步，最後確認一次才會送出（[詳細說明](#使用-mac-app)）。

## 運作方式

Instagram 的 API **不收本機檔案**，只會到一個公開網址去抓圖，所以需要一個暫存的儲存空間
（Cloudflare R2 這類 S3 相容服務）。檔名隨機、網址短效，發佈完（或失敗時）立刻刪除。

```mermaid
flowchart LR
    A[本機 JPEG] -->|上傳| B[你的儲存空間<br/>簽名網址 · 短效]
    B -->|Instagram 來抓| C[建立容器]
    C --> D[等待 FINISHED]
    D --> E[發佈]
    E --> F[記錄已發佈]
    F --> G[刪除暫存檔]
```

---

## 事前準備：帳號、Meta App、儲存空間

這些要自己做一次，App 的設定精靈會一步一步帶你並檢查每一項。

> [!IMPORTANT]
> 所有密鑰都由你自己輸入，存進 Mac 鑰匙圈。**不要把 token 或金鑰貼給任何人。**

> [!CAUTION]
> 在 Meta 後台**不要按「新增到應用程式檢閱」**，那會讓帳號永久變成技術供應商，無法復原。

<details open>
<summary><b>1. Instagram 專業帳號</b></summary>

Instagram → 設定 → 帳號類型 → 切換為**商業**或**創作者**帳號。

</details>

<details>
<summary><b>2. Meta 開發者 App（約 10 個步驟）</b></summary>

到 [developers.facebook.com](https://developers.facebook.com) 登入並完成開發者註冊，然後：

| 步驟 | 做法 |
|---|---|
| 建立應用程式 | 名稱**不能含 IG、Insta、Gram、FB**（Meta 會拒絕），隨意取名並填信箱 |
| 使用案例 | 選「**管理 Instagram 的訊息和內容**」（可先用左側「內容管理」篩選） |
| 商家 | 選「我還不想連結商家資產管理組合」；要求頁沒有條件，直接下一步並建立 |
| 權限和功能 | 確認 `instagram_business_basic`、`instagram_business_content_publish` 顯示「可供測試」即可 |
| 應用程式角色 | 新增人員 → **Instagram 測試人員**，填你的 Instagram 帳號；再到 Instagram App 的「設定 → 應用程式和網站 → 測試員邀請」接受 |
| 產生權杖 | 在「含有 Instagram 登入的 API 設定」→「產生存取權杖」→「新增帳號」→「產生權杖」 |
| 授權畫面 | 只留「查看個人檔案和使用影音素材」與「**存取和發佈內容**」，其餘關閉，按「允許」 |
| 貼上 | 複製權杖，貼進 App 精靈。約 **60 天**有效，App 會提醒並可換發 |

</details>

<details>
<summary><b>3. 儲存空間（以 Cloudflare R2 為例）</b></summary>

開通 R2 需要綁定付款方式（有免費額度）。

1. 建立一個 **bucket**（私有，不要開公開存取），例如 `my-igpub-bucket`。
2. 建立 **API 權杖**：權限選「物件讀取和寫入」，**只套用在這個 bucket**。
3. 在 App 填：
   - **Cloudflare 帳戶 ID**：32 個英數字，只填這串，網址由 App 組成
   - Bucket 名稱
   - Access Key ID、Secret Access Key
4. 精靈的「測試連線」會實際上傳一個小檔再刪掉，確認金鑰與權限正確。

</details>

---

## 使用 Mac App

### 發佈照片：四個步驟

左邊的側邊欄會列出四個步驟，可以隨時點回前面的步驟修改（前一步沒完成時，後面的步驟會是灰色）。

| 步驟 | 做什麼 |
|---|---|
| **1. 選擇圖片** | 把 JPEG 或資料夾拖進視窗，或按「加入照片…」。同名的 `.txt` 會自動當作文案。點照片（縮圖或檔名都可以）選取或取消；**按住 Shift 再點另一張，可連選中間所有照片**；「取消全選」一次取消。**點選的順序就是發佈順序**，縮圖上的數字就是第幾張。選「單張」（每張各發一則）或「多張」（合成一則，2 到 10 張） |
| **2. 排列順序** | 已選的照片依發佈順序排好，**拖曳**一張到另一張上就能換位置。多張貼文的第 1 張是封面；單張貼文依這個順序一則一則發 |
| **3. 編輯內容** | 每則貼文左邊是即時預覽，右邊是文案、合作夥伴、AI 標示、替代文字、標記人。畫面頂端顯示暫存上傳的進度 |
| **4. 發佈** | 最後確認：貼文發佈後的樣子與主頁格狀並排。按「發佈」後再確認一次，之後才顯示發佈進度。發完回到第 1 步，可以接著加新照片再發一輪 |

> [!WARNING]
> 貼文發佈後立刻公開，**App 無法撤回**，只能到 Instagram 手動刪除。

**暫存上傳的規則**：選好照片進到第 2 步時，**照片就會開始上傳到你自己的儲存空間**（最多同時 3 張），不是等到按「發佈」才上傳。檔名隨機，發佈成功會刪除；取消勾選的照片會刪除；關掉 App 沒用掉的，下次打開 App 並選照片上傳時自動清掉（只會刪檔名完全符合本 App 格式的檔案）。如果某張暫存失敗，不影響發佈，按發佈時會再上傳一次。

### 預覽畫面

依 Instagram 貼文版型模擬：頭像列、依裁切規則裁好的照片、`1/8` 與圓點、愛心留言分享收藏列、文案、標記人與 ALT 標示。
右邊是這則貼文所有能設定的項目：

| 項目 | 說明 |
|---|---|
| 文案 | 最多 2200 字、30 個主題標籤、20 個 @提及。直接打 `#標籤`、`@帳號`；被 @ 的人會收到通知 |
| 替代文字 | 給看不到照片的人聽的描述，最多 1000 字，每張照片各自設定 |
| 標記人 | 在預覽圖上點一下放位置，填對方帳號（須是公開帳號），一張最多 20 人 |
| 合作夥伴 | 最多 3 個帳號；**必須是公開帳號，名稱要打對**，否則 Instagram 會拒絕整則貼文；多張貼文設在整則上 |
| AI 生成 | 勾選會顯示「AI 資訊」標示；多張貼文設在整則上 |

> 預覽依 Instagram 的版型與裁切規則估算，**實際畫面以 Instagram 為準**。標記位置的換算要等真實發佈才能確認。

### 其他功能

- **照片規格**：只收 JPEG。Instagram API 的上限是 8 MB。**預設照原檔上傳，畫質完全不改變**；超過 8 MB 的照片 Instagram 可能會拒絕，
  這時到「設定 → 發佈預設」開啟「超過上限的照片，發佈時自動縮小」：先在原尺寸降一點畫質，不夠才縮小尺寸，轉成 sRGB，原檔不動，
  縮小後的副本不含 GPS 等位置資訊。比例依 4:5 到 1.91:1 裁切，多張貼文全部依第一張。
- **速度**：多張貼文最多同時處理 3 張；向 Instagram 詢問處理進度的間隔從 2 秒開始逐步拉長，最多到每分鐘一次。
- **失敗時**：錯誤訊息會寫明是哪一步、哪一張失敗，並附上 Instagram 回傳的詳細說明與追蹤碼；單張模式已經成功發佈的照片會自動取消勾選，重試不會重複發佈。
- **發佈當下斷線**：App 會向 Instagram 查詢這則貼文的狀態。送出前會先記為「未確認」，所以途中當機也不會重複發佈。無法確認時會停止，**請到 Instagram 查看**；確定沒有發出，再重新勾選發一次。
- **重複發佈保護**：以檔案內容的雜湊記錄已發佈的照片，同一張預設不勾選；同一張照片用不同檔名加入兩次，第二張會略過。紀錄檔讀不出來或寫不進去時會停止發佈。
- **24 小時額度**：側邊欄顯示已發佈數量。
- **token 換發**：到期前提醒，滿 24 小時後可在 App 內換發，不用重做設定。
- **設定（⌘,）**：帳號、R2 金鑰、發佈預設、紀錄與隱私（含版本與更新、匯出診斷資訊、移除所有資料）。
- **自動更新**：啟動時每天最多檢查一次，可在設定關閉。有新版時在發佈畫面按「立即更新」，App 會下載、驗證、替換自己並重新開啟。

---

## 使用命令列工具

<details>
<summary><b>展開說明</b></summary>

需要 Python 3.11 以上，**只用標準函式庫**。macOS 內建的 `python3` 常是 3.9，請改用 `python3.12` 之類。

```sh
cp config.example.toml config.toml          # 填 user id、endpoint、bucket；config.toml 不會進 git
python3.12 -m igpub check                                   # 檢查設定、token、帳號與額度
python3.12 -m igpub publish ~/Pictures/out --dry-run        # 只列出會發佈什麼，不連網
python3.12 -m igpub publish ~/Pictures/out                  # 發佈資料夾裡尚未發佈的 JPEG
python3.12 -m igpub publish a.jpg --caption "範例文案 #sample"
python3.12 -m igpub publish 1.jpg 2.jpg 3.jpg --carousel --caption "多張"   # 2~10 張一則
```

密鑰只從**環境變數**或 **macOS 鑰匙圈**讀取（service `img_to_ig`；Mac App 存的合併項目、單筆項目、舊版 `igpub` 都讀得到），絕不放設定檔：

```sh
security add-generic-password -s img_to_ig -a access_token -w      # 會提示輸入，不會留在 shell 歷史
security add-generic-password -s img_to_ig -a s3_access_key -w
security add-generic-password -s img_to_ig -a s3_secret_key -w
```

單張模式一次最多發 10 則，其餘留到下次執行（`max_per_run`，可設 1 到 25）；超過 8 MB 的檔案會略過（`max_bytes`）。兩項都在 `config.toml` 調整。
Mac App 的單次上限同樣預設 10 則（1 到 25，在「設定 → 發佈預設」），但超過時會請你減少勾選；檔案最大可以選到 64 MB。

發佈當下斷線而無法確認結果時，會先記為發佈過並停止。請到 Instagram 查看；確定沒有發出，再單獨對那個檔案加上 `--again` 重發（`--again` 會略過紀錄檢查，不要用在整個資料夾）。

命令列工具尚未支援替代文字、標記人、合作夥伴與 AI 標示（只有 Mac App 有）。
已發佈紀錄在 `~/.img_to_ig/published.json`，和 Mac App 共用（舊位置 `~/.igpub` 會自動搬過來）。

</details>

---

## Instagram API 能做與不能做的事

依 Meta 官方文件（2026 年 10 月查閱）整理。我們走的是「**Instagram 登入**」，不需要 Facebook 粉絲專頁。

### 能做，這個 App 已經做了

| 功能 | 說明 |
|---|---|
| 發佈單張照片 | JPEG、8 MB 以內、比例 4:5 到 1.91:1、寬 320 到 1440 像素、sRGB |
| 發佈多張貼文 | 最多 10 張，**全部依第一張的比例裁切**；算一則貼文 |
| 文案、主題標籤、@提及 | 2200 字、30 標籤、20 提及 |
| 查詢 24 小時發佈額度 | 以 API 回報為準（文件一處寫 100、另一處寫 50） |
| 換發長效 token | 需滿 24 小時 |

### 能做，已做，但**未實測**

文件沒有明確說明 Instagram 登入是否支援，需要真實帳號確認。

| 功能 | 限制 |
|---|---|
| 替代文字 | 只限圖片，1000 字 |
| 標記人 | 對方須是公開帳號；位置以 0 到 1 的比例指定；圖片必填位置 |
| 合作夥伴 | 最多 3 個；限單張、多張、Reels；限時動態不行 |
| AI 生成標示 | 文件明確標示 Instagram 登入可用；多張貼文只能設在整則上 |

### 能做，但這個 App 還沒做

| 功能 | 說明 |
|---|---|
| 限時動態（圖片） | 建議 9:16；不支援連結、投票、地點貼圖；24 小時後消失 |
| 影片、Reels | MP4/MOV，最長 15 分鐘、300 MB；可設封面、是否同步到動態、音訊名稱 |
| 發佈後開關留言 | 要多開 `instagram_business_manage_comments` 權限 |
| 讀取貼文資料 | 網址、讚數、留言數等，只需現有權限 |
| 留言管理、私訊、洞察 | 需要額外權限；超出「發佈照片」的範圍，目前不打算做 |

### 這條路線做不到

| 功能 | 原因 |
|---|---|
| **地點標記** | 要用 Facebook 粉絲專頁的 ID，並需要 `pages_read_engagement`，Instagram 登入沒有 |
| **商品標籤、廣告** | 文件寫明這個 API 設定不支援 |
| **付費合作標示** | 只限 Facebook 登入 |
| **刪除貼文** | 只有 Facebook 登入支援，所以 **App 無法撤回已發佈的貼文** |
| **編輯文案** | 發佈後文案唯讀 |
| **排程發佈** | API 沒有排程功能；要排程只能由本機到時間再發（電腦必須開著） |
| **直接上傳本機檔案** | API 只會到公開網址去抓圖，所以一定要有暫存儲存空間 |
| **濾鏡、分享到其他平台** | 不支援 |

> [!NOTE]
> 自己用時，帳號要是 App 的**測試人員**（開發模式）。要讓**不在名單裡的人**使用你的 Meta App，需要 Meta 的 App 審查，超出本專案範圍。
> 本專案的做法是**每個人建自己的 Meta App**。每個帳號每天最多建立 400 個容器；容器 24 小時沒發佈就過期。

---

## 隱私與安全

### 資料放在哪裡

| 資料 | 位置 |
|---|---|
| Instagram 權杖、儲存空間金鑰 | Mac 鑰匙圈（一個項目，service `img_to_ig`，account `bundle`） |
| 設定（帳號名稱、儲存空間網址、bucket） | `~/Library/Application Support/img_to_ig/config.json`（0600）與 App 偏好設定 |
| 已發佈紀錄（檔案雜湊、貼文編號、檔名） | `~/.img_to_ig/published.json`，權限 0600 |
| 照片 | 從選好照片進到第 2 步起，暫存在**你自己的**儲存空間，隨機檔名；發佈完、失敗或取消勾選時刪除，沒用掉的在下次打開並上傳照片時清掉 |

「設定 → 紀錄與隱私 → 移除所有資料」可清除鑰匙圈項目、設定與偏好。**已發佈紀錄預設會保留**，避免之後重複發佈；要一起清掉，請勾選「同時清除發佈紀錄」。

### 網路連線（App 只會連到這些）

| 對象 | 用途 |
|---|---|
| `graph.instagram.com` | 發佈與查詢。**權杖只會送到這裡**，程式每次請求前檢查主機白名單 |
| 你自己的 R2 網址 | 上傳與刪除暫存照片 |
| `api.github.com`、`github.com`（及其下載網域） | 檢查與下載更新，不送出任何帳號、照片或權杖 |

只允許 https、不跟隨轉址（更新下載只允許轉到 GitHub 的網域）。沒有任何分析或回報。

### 自動更新的安全設計

更新只有在**全部**符合時才會安裝：

1. 版本號比現在新
2. 下載網址在白名單內
3. 檔案大小與 SHA-256 吻合
4. 壓縮檔內容只有一個 `img_to_ig.app`，且沒有指向外部的連結，解壓大小有上限
5. **簽章符合目前這個 App 的簽章規則**（相同 App 識別碼與相同簽章憑證）

任何一項不符就停止，不會動到目前的 App。

<details>
<summary><b>為什麼鑰匙圈會問你兩次？</b></summary>

macOS 對「簽章身分和建立項目時不同的 App」，讀取時會跳出兩個授權視窗，這是系統規則。
按「永遠允許」之後，同一個簽章身分的版本（包含自動更新後的版本）不會再問。
你輸入的是你的 Mac 登入密碼，App 拿不到它。

</details>

回報安全問題請見 [SECURITY.md](SECURITY.md)。

---

## 疑難排解

<details>
<summary><b>展開常見問題</b></summary>

| 現象 | 原因與處理 |
|---|---|
| App 打不開、說無法驗證開發者 | 沒有 Apple 公證，處理方式見〈[下載與安裝](#下載與安裝mac-app)〉 |
| Meta 說 App 名稱不能用 | 名稱不能含 IG、Insta、Gram、FB |
| 測試連線說權杖無效 | 權杖過期或貼錯。回 Meta 後台重新「產生權杖」，舊的會失效 |
| 說缺少權限 | 授權時漏選「存取和發佈內容」。重新產生權杖並勾選 |
| 照片被略過 | 和已加入的照片內容相同、不是 JPEG，或超過大小上限：Mac App 是 64 MB，命令列預設是 8 MB（`config.toml` 的 `max_bytes`） |
| 超過 8 MB 的照片發佈失敗（Mac App） | Instagram 拒絕了原檔。到「設定 → 發佈預設」開啟自動縮小，或自己匯出較小的檔案 |
| 儲存空間測試失敗 | 帳戶 ID 不是 32 個英數字，或 API 權杖沒有套用到這個 bucket |
| 發佈後貼文被裁切 | Instagram 只收 4:5 到 1.91:1，多張貼文依第一張裁切；預覽畫面可以先看到 |
| 檢查更新沒有反應或找不到 | 網路問題，或還沒有發佈過版本 |
| 每次重新建置都要重新授權鑰匙圈 | 開發時才會發生，請用固定憑證簽章（見〈開發〉） |

</details>

## 已知限制

- **尚未確認能用真實 Instagram 帳號從頭到尾完成發佈。** 只有部分步驟實際送到 Instagram 過（見下面 `@帳號` 那一項）；端點與參數依官方文件撰寫，自動測試只用假的網路回應。
- 標記人的座標是否以「裁切後的畫面」為基準，文件沒有明講，要實測確認。
- App 用自簽憑證簽章；憑證如果遺失或更換，所有人都要手動重新安裝一次。
- Meta 後台常改版，精靈中的按鈕名稱可能與你看到的不同。
- 超過 8 MB 的原檔實際會不會被 Instagram 拒絕，尚未用真實帳號確認（預設照原檔上傳，失敗時再開啟自動縮小）。
- 文案裡的 `@帳號` 在多張貼文的發佈步驟曾被 Instagram 以「Invalid user id」拒絕，原因還沒查清楚；建立貼文容器階段帶 `@` 是正常的。

---

## 開發

```sh
cd IGPubApp
./scripts/verify.sh        # 編譯、單元測試、密鑰掃描、簽章檢查、啟動測試（提交前必跑）
./scripts/build_app.sh     # 產出 build/img_to_ig.app
./scripts/release.sh       # 打包 dist/ 裡的 img_to_ig-版本.zip、.dmg 與各自的 SHA-256（不會自己上傳）
```

```sh
python3.12 -m unittest discover -s tests -t .     # Python 測試
```

- **簽章憑證**：`build_app.sh` 會用登入鑰匙圈裡名為 `img_to_ig Release Signing` 的憑證簽章；找不到時退回臨時簽章。
  自動更新要求新舊版是同一個簽章身分，所以**請務必備份這張憑證（連同私鑰，加密後離線保存），且絕不放進 git、CI 或雲端硬碟**。
- 版本號在 `IGPubApp/VERSION`，每版的改動寫在 [CHANGELOG.md](CHANGELOG.md)，發佈用的 git 標籤是 `v版本號`，資產名稱必須是 `img_to_ig-版本號.zip`。
- 鑰匙圈 service（`img_to_ig`）與紀錄檔路徑（`~/.img_to_ig/published.json`）由 App 與命令列工具共用，兩邊必須一致。
- 所有網路請求都要走注入的 `HTTPClient`（Swift）或 `net.http`（Python），測試才能用假回應取代。

## 授權

[MIT License](LICENSE)。你可以自由使用、修改、散佈，但要保留著作權聲明；軟體按現狀提供，不附任何保證。

- MIT 只授權這份程式碼。**Instagram、Meta、Cloudflare 的名稱與標誌屬於它們各自的擁有者**，本專案與它們沒有關係。
- **簽章憑證不在授權範圍內。** 如果你要自己改版發佈，請用你自己的簽章憑證，並把
  `UpdateChecker.repo`（`IGPubApp/Sources/IGPubCore/Updater.swift`）改成你自己的 repo，
  否則你的使用者會去檢查本專案的更新，而且收不到你的版本。
