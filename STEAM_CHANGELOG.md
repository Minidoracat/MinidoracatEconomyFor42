[h1]Minidoracat Economy for B42 42.23.0-0.40.0[/h1]
[i]2026-12-23[/i]

[b]English summary[/b]
[list]
[*] Servers whose economy records were split between two folders after the 42.23 update now have them joined on the next start. The economy turns back on without extra tools.
[*] The old folder is never changed. If the two parts cannot be joined safely, the economy stays off and the server console says why.
[*] After more than 24 hours of downtime, auctions with bids are now cancelled too: items go back to the seller and bids are refunded.
[*] The server console now warns owners when the old economy folder was removed before its records were joined.
[*] Listings voided by an admin no longer return to the market when the world goes back to an earlier save.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]升級後經濟紀錄分成兩段的伺服器，開服就會自動接好[/b]：遊戲先升到 42.23、MOD 還沒更新就開過服的伺服器，新舊資料夾會各有一段紀錄。先前經濟系統會停用，服主要另外裝工具合併。現在更新後的同一次開服就會自動接成一份並啟用，服主不用動手。
[list]
[*] 玩家餘額、上架物品和信箱不受影響，舊資料夾也不會被改動。
[*] 無法確定接起來是對的時候仍會停用，面板和伺服器紀錄檔會說明原因。
[/list]
[*] [b]舊的經濟資料夾太早被移走時會提醒服主[/b]：紀錄還沒接起來、舊資料夾就不見了，伺服器紀錄檔會印出警告，說明商店價格和保留的帳號名稱可能受影響，以及怎麼救回來。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器停機超過一天後，有人出價的拍賣沒有取消[/b]：從 42.23.0-0.35.0 起，停機超過 24 小時再開服，有人出價的拍賣還是繼續進行，時間到照原價成交。現在會照規則取消：物品退回、出價的錢退還。
[list]
[*] 出價的貨幣和拍賣對不起來、無法確認該退哪一種錢時，那場拍賣會保持原狀，等管理員處理。
[*] 退款當下失敗的拍賣不再接受出價、也不會成交，伺服器每分鐘重試，退成功才結束。
[*] 開服後還沒存檔就又當機，下一次開服會把前一次的停機時間一起算進去。
[*] 開服時看不出停機多久的話，進行中的拍賣也會全部取消，物品和出價的錢都退還。
[/list]
[*] [b]管理員作廢的刊登，可能在世界回到較早的存檔後又回到市場[/b]：從 42.23.0-0.38.1 起，搬過舊資料夾、而且舊資料夾還留著的伺服器有機會遇到，機率很低。現在讀到的紀錄前後不一致時會先保留、稍後重讀，不會直接把刊登放回去。
[/list]
