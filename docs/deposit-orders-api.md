# 存入訂單 API（外部積分存入）

給想把自己的積分系統接進遊戲的服主：玩家在外部服務（Discord bot、QQ 群機器人、網站……）花積分，遊戲裡的錢包收到對應的貨幣。Discord 的 Watchcord 是第一個接上的來源；其他來源用同一個端點，只要在訂單帶上自己的來源代號與顯示名稱。

設計背景（存檔水位、崩潰自癒、帳本科目）見 [`economy-persistence-and-integration.md`](economy-persistence-and-integration.md) §5。

## 前提

- 伺服器主機上跑著 `companion/`（Node ≥24），並且設了 `HMAC_SECRET`。companion 只該綁內網位址，防火牆只放行要下單的服務。Build 42.22.2 預設讀寫 `{cachedir}/Lua/MinidoracatEconomy/`；Build 42.23+ 須在 companion `.env` 明確指定 `ECONOMY_DIR` 為新根絕對路徑 `{cachedir}/mod_storage/minidoracateconomyfor42/MinidoracatEconomy`，並將 `COMPANION_STATE_DIR` 設為經濟資料根目錄之外的獨立私有目錄（切換時保留舊 `orders.json`／checkpoint／hash／匯出世代，切點停單與回滾程序見 [`../README.md`](../README.md)「資料目錄、檔案保全與 42.23 儲存路徑切換」）。
- **持有共享密鑰的服務都能下單**，也都會用到伺服器的每日存入上限；密鑰只交給你信任的服務。
- 外部服務要自己知道玩家的 SteamID64 與要入帳的 PZ 登入名（用 `GET /accounts?steamId64=` 查該 Steam 綁定的帳號）。
- 自訂來源要伺服器的 MOD 與 companion **兩邊都是支援來源的版本**。`GET /currencies` 回應的 `sources: true` 表示兩邊都已更新：
  - `sources: false`：companion 是新版、伺服器 MOD 是舊版。帶非 `discord` 來源或帶 `sourceName` 的訂單會被拒絕（409 `source_unsupported`），不會被記成 Discord 的存入，也不會默默丟掉名稱。
  - **回應沒有 `sources` 欄位**：companion 是舊版。它會把 `source`／`sourceName` 丟掉、照樣回 202，訂單被記成 Discord 的存入。這時不要送自訂來源的單。MOD 會隨 Workshop 自動更新，companion 要服主手動更新，所以這是最常見的混版。
- **伺服器 MOD 不要在還有自訂來源訂單沒結算時降回舊版**：能力檢查只在受理當下做，已經寫進 inbox 的單會被舊版記到 Discord 帳戶。要降版先停止送自訂來源的單，等它們都 `durable: true` 再換版。

## 請求簽章

每個請求帶兩個標頭：

- `X-Timestamp`：Unix 秒數，和 companion 主機時間相差不超過 300 秒。
- `X-Signature`：`HMAC-SHA256(secret, "<timestamp>\n<METHOD>\n<path+query>\n<body>")` 的十六進位字串；GET 的 body 是空字串。

簽章不對回 401 `unauthorized`。請求本文上限 64 KiB，超過回 413 `body_too_large`。

## 流程

1. `GET /currencies`：取得可存入的幣別、目前比率（`exchange.pointsPerCoin`）、單筆範圍（`perOrderMin`／`perOrderMax`）與 `rateVersion`；用自訂來源時先確認 `sources` 是 `true`。
2. 在你那邊扣玩家的積分、記下訂單，再 `POST /orders`（下節）。
3. 用 `GET /orders/<orderId>` 或 `GET /ledger` 看結果：`deposited` 表示已入帳；`durable: true` 表示這筆已確認存檔，不涵蓋人工回退世界或備份。
   - 查單回 `held: true` 時，索引與存檔或事件的結果互相矛盾。保留 `conflict` 與原始扣點紀錄，交由服主核對；不得自動退點、補發或改號重送。此時 `durable` 是 `false`，`status` 可能仍顯示上次保存的結果。
4. 退回積分的時機：
   - 只有**這張單第一次送出**就收到明確的 4xx（`order_conflict` 除外），而且之前沒有任何一次結果不明的嘗試時，才能直接退回：這張單從沒進 inbox。
   - 只要這張單曾經有一次結果不明（連線中斷、逾時、5xx），之後的回應都不能當退款依據，包括重送時收到的 401 或 400：第一次可能已經受理了。這時用 `GET /orders/<orderId>` 查，回 404（`status: "unknown"`）才表示 companion 從沒收過；查的時候不要有同一張單的請求還在路上。**這個 404 只在保留期限內可信**：第一次送出已經超過 30 天（見下面的保留期限），或 companion 的資料曾經遺失時，404 也可能是一張早已入帳、紀錄已清掉的單；這時不要自動退回或重送，用你自己的扣點紀錄和伺服器帳本（該來源外部帳戶的交易）人工對帳。
   - 已受理的單只看 `status` 與 `durable`：`failed` 而且 `durable: true` 之後才退回，不論 `reason` 是什麼；遊戲端處理失敗訂單同樣會推進帳本序號（`S.nextSeq()`），讓拒絕結果必須隨世界存檔確認，在那之前伺服器可能回滾並重新處理同一張單。`deposited` 不退回。

`GET /ledger` 回傳伺服器的所有事件（來源為經濟資料根目錄下的 `events-YYYYMMDD.json`），不只你的訂單。判斷一筆 `exchange.deposited`／`exchange.failed` 是不是你的：先用 `orderId` 找你已扣點的訂單，再核對 `source`、`username`、`currency`、`amount` 和你記下的一致；找不到的不要處理。

**`durable` 變成 `true` 時不會多出一筆事件**：用 `GET /ledger` 的游標往前讀時，一筆事件第一次讀到可能還是 `durable: false`，之後游標就不會再回到它。把還沒 durable 的訂單記下來，游標照常往前，這些訂單另外用 `GET /orders/<orderId>` 查到 durable 的終態才結案。

**外部服務必須永久保存訂單與結果，永不重用單號**：companion 的訂單索引（`COMPANION_STATE_DIR/orders.json`）保留未結案、有衝突或仍有 inbox 檔的訂單；無衝突、已結案且 inbox 檔已移除的索引滿 30 天後可被清理。之後同一個 `orderId` 可能被當成新單。伺服器查得到那個單號付過款、收到的檔案內容卻不同時，遊戲端不替這份檔案產生任何結果：不入帳也不回報失敗，檔案留在 `inbox/`，主控台印 `deposit <orderId> held`，由服主核對後移除檔案。這時查單可能停在未結案，也可能仍回第一次那張單的結果，不能當成這份檔案已處理。超過保留期限、索引遺失或跨版切換／回滾後切勿自動重送或自動退點；遇到 409 `order_conflict` 或歸屬不明時，請比對自己的扣點紀錄與伺服器外部帳戶（`EXTERNAL_<source>_<currency>`）。

## `POST /orders`

```json
{
  "orderId": "qq-20261211-0001",
  "steamId64": "76561198000000000",
  "username": "player1",
  "currency": "cat",
  "points": 1000,
  "amount": 1000,
  "rateSnapshot": 1,
  "rateVersion": 3,
  "source": "qq",
  "sourceName": "QQ 群機器人"
}
```

| 欄位 | 說明 |
|---|---|
| `orderId` | 冪等鍵，1–64 字元的英數、`_`、`-`。帶了 `source`（而且不是 `discord`）時必須以 `<source>-` 開頭。保留檔名 `CON`、`PRN`、`AUX`、`NUL`、`COM1`–`COM9`、`LPT1`–`LPT9`（不分大小寫）不得作為 `orderId`；既有保留名訂單請在切換前核清，勿改名重送。 |
| `steamId64` | 玩家的 SteamID64（十進位字串）。`username` 必須是這個 Steam 綁定的帳號。 |
| `username` | 要入帳的 PZ 登入名。 |
| `currency` | 幣別 id（來自 `GET /currencies`）。 |
| `points`／`amount` | 花掉的積分與換得的貨幣；`amount` 必須等於 `floor(points / rateSnapshot)`。 |
| `rateSnapshot`／`rateVersion` | 下單時的比率與版本，必須是 `GET /currencies` 目前的值。 |
| `reason` | 選填，只寫進 companion 的紀錄（最多 200 字）。 |
| `source` | 選填，來源代號：小寫英文字母開頭，後面接小寫字母或數字，共 1–16 字元（不能有底線、大寫）。沒帶就是 `discord`。 |
| `sourceName` | 選填，遊戲裡顯示的來源名稱：1–32 個字元（UTF-16 單位），必須是完整的 Unicode 字元（不能有落單的 surrogate），不能有換行、其他控制字元或 U+2028／U+2029，前後不能有任何空白字元。不分語言，所有玩家看到同一個字串。 |

### 來源名稱與登錄

- 來源在它**第一筆成功入帳**時由伺服器登錄；失敗的單（包括伺服器最後檢查才拒絕的）不會登錄來源，也不會改名。
- 同一來源之後的成功訂單帶了不同的 `sourceName`，伺服器就改用新名稱，並推給所有在線玩家；沒帶 `sourceName` 的訂單沿用已登錄的名稱。要改名，只在新訂單帶新名稱。改名依伺服器處理訂單的順序生效：同時有幾張帶不同名稱的單在路上時，最後處理的那張決定名稱。
- 沒登錄過名稱的來源顯示代號本身；`discord` 預設顯示「Discord」。
- 伺服器最多登錄 16 個來源，**Discord 也佔一個**，所以其他來源最多 15 個。滿了之後，新來源的訂單以 `source_limit` 失敗，已登錄的來源照常存入。已登錄的來源目前無法從遊戲內移除。

### 比率與上限

比率、單筆範圍、每人每日與全服每日上限都是**幣別層級**的設定，所有來源共用：Discord 與你的服務同一天存入的貓幣，一起算進同一個上限。

## 回應

| 狀態 | `error` | 意思 |
|---|---|---|
| 202 | — | 已寫入 inbox，`status: "pending"`。 |
| 200／202 | — | 同一 `orderId`、同一內容的重送，而且 companion 的索引還能比對內容：回目前狀態並帶 `duplicate: true`。索引已無法比對時回 409 `order_conflict`（見下）。 |
| 400 | `invalid_json`、`invalid_body` | 本文不是 JSON 物件或缺 `orderId`。 |
| 400 | `invalid_orderId` | `orderId` 格式不對或為作業系統保留檔名；帶 `expectedPrefix` 時是少了來源前綴。 |
| 400 | `invalid_source` | `source` 或 `sourceName` 不合上面的規則（包括送了非字串或 `null`）。 |
| 400 | `invalid_steamId64`、`invalid_username`、`invalid_amount`、`invalid_rate` | 欄位格式不對。 |
| 400 | `unknown_currency`、`amount_mismatch`、`order_range` | 幣別不能存入、`amount` 算錯、超出單筆範圍（帶 `min`／`max`）。 |
| 403 | `account_not_bound` | `username` 不屬於這個 `steamId64`。 |
| 409 | `order_conflict` | 同一 `orderId` 已用不同內容下過單，或 companion 找得到這張單（inbox 檔或結果）卻已無法比對內容（例如它在寫完訂單後當機）。這張單已受理過，不要退回積分，照「流程」第 4 點用 `GET /orders/<orderId>` 判斷。對自己從沒送過的 `orderId` 收到這個錯誤，表示別的服務用了同一個編號：不要把那張單的結果當成自己的。`GET /orders/<orderId>` 回應有 `event` 時可以看 `event.source`、`event.username` 確認；沒有 `event` 就無法確認歸屬。確定是第一次送出就撞號時，換一個新編號重送、不要重複扣點；無法確定時把這張單留著人工對帳。 |
| 409 | `rate_changed` | 比率或版本已更新，回應帶目前的 `currencies`；重新顯示給玩家後再下單。 |
| 409 | `currency_disabled` | 幣別暫停中。 |
| 409 | `source_unsupported` | 伺服器的 MOD 還不支援自訂來源（`GET /currencies` 的 `sources` 是 `false`），而這張單帶了非 `discord` 的 `source` 或帶了 `sourceName`；這張單沒有進 inbox。`sources` 欄位不存在時 companion 太舊，不會回這個錯誤（見「前提」）。 |
| 413 | `body_too_large` | 本文超過 64 KiB。 |
| 503 | `config_unavailable`、`inbox_unavailable` | companion 還沒讀到伺服器設定，或寫不進 inbox；稍後用同一張單重送。 |

**重送要和第一次一模一樣**：同一張單重送時不要多帶或少帶 `source`／`sourceName`，內容不同就是 409 `order_conflict`。companion 已經受理過的 `orderId`，重送時欄位格式不對也回 409 `order_conflict`，不回 400：這張單已經在處理，不要退回積分。

## 遊戲端的失敗原因

companion 收下的單仍由伺服器做最後檢查，失敗時事件 `exchange.failed` 的 `reason` 會是下列之一，該單不再處理：

`invalid_order`、`invalid_source`、`source_limit`、`unknown_currency`、`not_exchangeable`、`currency_disabled`、`rate_mismatch`、`amount_mismatch`、`order_range`、`daily_cap`（帶 `scope`：`account` 或 `server`）、`account_frozen`（玩家帳戶被凍結）、`balance_cap`（入帳會超過貨幣餘額上限）。

帳本日後可能加入其他錯誤碼。退回積分只看上一節的 `status`／`durable` 規則，不要用這份清單判斷。

## 遊戲裡看得到的

- 玩家在線時收到「<來源名稱> 存入：<金額> <幣別>（<積分> 積分）」通知；錢包紀錄與對帳單把對方寫成「<來源名稱> <幣別>」。
- 管理台金流頁把所有存入放在「外部存入」群組，帳戶類別「外部來源」；用來源名稱或代號搜尋可以只看一個來源。「系統」頁列出每個來源累計存入多少。
- 帳本裡每個來源有自己的外部帳戶：Discord 是 `EXTERNAL_DISCORD_<幣別>`，其他來源是 `EXTERNAL_<source>_<幣別>`；它的餘額負值就是這個來源累計換進的幣，可以和你自己扣掉的積分對帳。
