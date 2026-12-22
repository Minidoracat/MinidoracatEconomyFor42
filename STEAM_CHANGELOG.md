[h1]Minidoracat Economy for B42 42.23.0-0.38.1[/h1]
[i]2026-12-23[/i]

[b]English summary[/b]
[list]
[*] Servers updating from 42.22: Economy now carries its old data over on the first start, checks it, and leaves the old folder untouched. Pages no longer just time out.
[*] When Economy cannot start, the panel now says why and what the server owner should do.
[*] A deposit order delivered twice no longer uses up the daily limit or notifies the player again.
[*] A brand-new world no longer takes over the 42.22 Economy records of another world; the panel explains what to move.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]從 42.22 升級到 42.23 後，經濟系統每一頁都逾時[/b]：伺服器第一次開服會自動把舊的經濟資料帶過來，核對過才啟用，服主不用動手。舊資料夾不會被改動或刪除。已經停在這個狀況的伺服器，更新後重新開服就會恢復；如果曾在 42.23 用更早的版本開過服，兩個資料夾會各有一段紀錄，面板會提示服主先合併。
[*] [b]經濟系統不能啟用時，面板會說明原因[/b]：原本每一頁都只顯示逾時，玩家和服主都看不出發生什麼事。現在打開面板會看到「經濟系統未啟用」、原因和服主該怎麼做。
[*] [b]經濟系統停用時，登錄過的原版 ATM 機台仍受保護[/b]：不會因為經濟系統沒啟用就能被一般玩家拆走。
[*] [b]同一筆外部儲值重複送達時不再影響玩家[/b]：先前錢不會多給，但會再佔一次當日儲值額度、再通知一次；匯率或上限改過時，還可能把已入帳的單回報成失敗。現在同一張單再送來，只要伺服器還記得那次入帳（最近 2,000 筆交易），就回報原本的結果；單號付過款、內容卻不同的檔案會留著等服主核對，不入帳也不回報失敗。
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]全新世界不再接手另一個世界留下的 42.22 經濟紀錄[/b]：不論還沒搬或已經搬過，遇到這種情況經濟系統會停用，並在面板說明怎麼處理。
[/list]
