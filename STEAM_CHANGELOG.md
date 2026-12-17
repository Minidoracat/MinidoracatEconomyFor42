[h1]Minidoracat Economy for B42 42.23.0-0.36.0[/h1]
[i]2026-12-17[/i]

[b]English summary[/b]
[list]
[*] Shops can now buy back items in batches at fixed or random times; unused lots carry over until the daily reset.
[*] The Sell window shows how many lots the shop can take and how many you can sell, without revealing random opening times.
[*] Switching wallets now refreshes buyback limits, and late updates no longer roll back shop quantities.
[*] The inventory error clears after a successful retry, but price changes still need confirmation.
[*] With the new UI library, quantities appear centered between the minus and plus buttons when buying, selling or filling buy orders.
[*] Admins with write access can credit themselves with a reason and an audit entry. Self-debits still require an extra grant.
[*] Permission denials now stop the wait for transfers, account actions and searches. Reconciliation keeps all online accounts and counts offline accounts beyond the first 1,000.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]商店能分批收購[/b]：服主可以自訂時刻和份數，或按每 12、8、6 小時重排，排錯可復原。多項商品一起排時，若有商品份數不夠，可以先預覽整組減少批數的結果，再決定是否套用。未設定時段的商品照舊全天收購
[*] [b]每日隨機收購[/b]：可為單項或多項商品設定每日批數、每批份數、開放時段和最短間隔。全服每天共用各商品的排程，總份數不變，重啟不重抽。管理員可查看當天的收購表；玩家會看到今天還有沒有機會，不會提前知道下一批的時間和份數
[*] [b]賣回商店前先看還能賣幾份[/b]：出售視窗會列出商店還能收幾份、下一批何時開放，以及背包裡最多能賣幾份。沒用完的收購份數保留到換日，每批不會重發個人或全服的幣額
[*] [b]買賣與交貨的份數置中[/b]：搭配支援數字置中的 UI 框架，商店購買、出售和求購交貨的份數會顯示在「−」和「＋」正中間。舊版框架仍可靠左輸入
[*] [b]切換登入帳號[/b]：換到不同錢包時，商店會重新取得該帳號的收購額度，不再沿用上一個帳號的出售視窗
[*] [b]管理員可為自己加款[/b]：有經濟寫入權就能在「玩家」頁查自己的登入帳號，填正數及原因加款。每筆都會記錄在帳本與稽核中，額度不變。自行扣款仍需額外授權，不能凍結或解凍自己
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]賣回商店[/b]：背包重新讀取成功後，出售視窗會清掉「背包讀取失敗」提示，仍需確認的改價提醒會保留
[*] [b]商店數量不再跳回舊值[/b]：換日、開放新一批收購或其他玩家買走限量商品時，較晚送達的舊資料不會蓋掉新的數量。中間少收到更新時，商店會自動重新讀取
[*] [b]沒有權限時的提示[/b]：轉帳、調帳、凍結或解凍帳戶遭拒時，視窗會顯示「沒有權限」。管理台對帳或搜尋玩家收到簡短的權限拒絕通知時，會立刻結束等待
[*] [b]全服對帳[/b]：狀態快照列出所有相關的在線帳號和最多 1,000 個離線帳號，另列省略數。全服統計、搜尋與重查不漏算。回覆過大時會保留上次結果並顯示提示，不再反覆等待
[/list]
