[h1]Minidoracat Economy for B42 42.23.0-0.41.0[/h1]
[i]2026-12-27[/i]

[b]English summary[/b]
[list]
[*] Shop products with a server-wide limit can now restock in several random batches a day. Players see that more is coming, not when or how much.
[*] They can also limit how many each player buys per day, so one player cannot empty a batch.
[*] A top-right notice tells online players about restocks, at most one every 30 minutes. Turn it off in Preferences.
[*] For products with a server-wide limit, "You bought today" now counts only your own purchases.
[*] Editing up to 1,000 products at once no longer drops older receipts, and buttons keep working after the server clock is set back.
[*] All new options are off by default. Back up catalog.json before going back to an older version.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]限量商品可以一天分幾批補貨，時間不公布[/b]：全服限購的商品，管理員在商店編輯按「販售補貨」可以改成「每日隨機」，設定一天最少到最多幾批、每批至少幾份、可以補貨的時段。每件商品每天各抽各的時間和份數，賣剩的留在架上到換日。
[list]
[*] 玩家在商品卡看到「今天還會補，時間不公布」；當天最後一批賣完才寫「今日售完」。
[*] 管理員儲存後重新開啟「販售補貨」，可以看到當天各批的時間和份數。
[/list]
[*] [b]全服限購的商品可以再限制每個人最多買幾份[/b]：設了之後，一個人不能把整批買光，買滿的商品卡會寫「今天已買滿」。以錢包帳戶計算。
[*] [b]補貨時右上角會提示[/b]：30 分鐘最多一則，會合併列出商品，今天已經買滿的不列。玩家可以在「偏好」關掉，服主也有沙盒總開關。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]全服限購的商品，「你今天已買」顯示的是全服賣出的份數[/b]：現在只算自己買的。
[*] [b]一次修改上千件商品時，前面幾筆收據和事件紀錄可能不見[/b]：餘額和物品都正確，只是紀錄少了幾筆。現在一次改 1,000 件商品的所有欄位也不會少。
[*] [b]伺服器主機的時鐘往回調之後，按鈕很久沒有反應[/b]：例如時鐘快了、自動校正回來時，同一個動作要等到原本的時間才有回應。現在會照常回應，不會重複扣款。
[*] [b]回主選單再連進重開過的伺服器，畫面可能停在舊的設定[/b]：貨幣、限額等設定現在會照新連上的伺服器顯示，不用關掉整個遊戲。
[*] [b]收購時區從 UTC−12 改成 UTC+12 後，商店還照前一天的時間表顯示[/b]：現在改完就換成新一天的時間表。
[/list]
