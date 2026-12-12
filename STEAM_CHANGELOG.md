[h1]Minidoracat Economy for B42 42.22.2-0.33.0[/h1]
[i]2026-12-12[/i]

[b]English summary[/b]
[list]
[*] The Economy Center and admin panel have a new layout: on a wide enough window, a row's details open in a side column inside the window instead of a separate popup.
[*] With details in the side column, the up and down keys move through the list and the details follow; Esc does not close them.
[*] Each currency now has its own balance pill at the top, and the wallet shows four summary cards for available, reserved, this month's income and spending.
[*] Lists keep one button per row: Sell in the shop, History in auctions, and Ask more and Ignore in buy orders are now on the detail card.
[*] The admin shop editor uses two columns and no longer needs scrolling at the usual window size.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]經濟中心與管理台換了新版面，明細不再另開一個小窗[/b]：視窗夠寬時，點一列的完整內容（明細卡）會出現在視窗內的右側欄，列表留在左邊一起看；視窗縮窄或字級調大時，明細照舊開在浮動小窗。明細卡的內容、按鈕與預設收合的技術資訊都和以前一樣
[list]
[*] 明細在右側欄時，用方向鍵上下移動，明細會跟著換成反白的那一列；按 Esc 不會關掉明細
[*] 管理台有列表的頁面（帳號、恢復、身分、刊登、拍賣、求購、金流、稽核、設定、賽季）同樣把明細放在右側欄
[/list]
[*] [b]頂端改成每種貨幣一顆餘額膠囊[/b]：顯示「可用｜保留」，位置列放不下時先縮位置說明，再省略幣名與保留金額，可用餘額一定看得到
[*] [b]錢包頁上方多了四張摘要卡[/b]：可用餘額、保留中、本月收入、本月支出；本月資料還沒讀完時會標示出來。對帳單的「對象／說明」拆成兩欄
[*] [b]商店、市場、拍賣、求購、信箱的列表更清爽[/b]：分頁、搜尋與篩選、重新整理和上架都收進列表卡上方的工具列；列表拿掉幣別欄（價格旁的圖示已代表幣別）；每列只留一顆淡色按鈕。商店的「出售」、拍賣的「紀錄」、求購的「還價」「忽略」改到明細卡上操作
[*] [b]管理台商店編輯改成兩欄[/b]：商品資料與每日份數並排、各幣別報價與收購狀態分段，刪除、取消、套用固定在表單底部；一般視窗大小下不用捲動
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]管理台「系統」頁的暫停交易數分開寫刊登和拍賣[/b]：「帳本與交易」區原本有兩列都叫「暫停交易待處理（幣別無法證明）」，只能靠位置分辨是哪一種；現在分別寫「暫停交易的刊登數」和「暫停交易的拍賣數」
[*] [b]管理台「報表」頁在小視窗不再疊字[/b]：視窗縮到最小時，俄文、西班牙文的「財富分布」標題會壓到右邊的「前 N 名／持有 %」膠囊；現在標題放不下時會截短，「貨幣總量」卡同樣處理
[/list]
