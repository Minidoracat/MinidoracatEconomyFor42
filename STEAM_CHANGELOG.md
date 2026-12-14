[h1]Minidoracat Economy for B42 42.23.0-0.34.1[/h1]
[i]2026-12-15[/i]

[b]English summary[/b]
[list]
[*] Requires Project Zomboid 42.23.0 on the server and for players.
[*] Claim returned items as usual after a rollback. The server now keeps the return record until you collect them.
[*] If a rollback undoes a skateboard purchase, the server takes back only verified originals. You keep your own replacement parts.
[*] Older boards with missing records stay intact for an admin to review.
[*] On 42.23 the economy pauses instead of starting a blank record while old data has not been moved yet.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]支援 Project Zomboid 42.23.0[/b]：這版起需要 42.23.0，伺服器與玩家都要先更新遊戲
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器回檔後寄回信箱的物品[/b]：還沒領的退件，伺服器會保留退回紀錄。玩家照常領取即可
[*] [b]滑板回檔後多出零件[/b]：回檔前領到的滑板就算拆過或換過輪子，伺服器也只會收回能核對的原件。換上去的自有零件會留在背包。舊板缺少紀錄或無法安全拆取時，會保留整板，交由管理員核對
[*] [b]升級到 42.23 時保護舊帳號與交易紀錄[/b]：伺服器若還有未搬完的舊資料，會暫停經濟系統，不會另開一份空白紀錄。管理面板會顯示目前的資料位置
[*] [b]外部積分存入[/b]：失敗訂單也要等這筆結果存進世界後才確認；重新啟動時，未確認的訂單會繼續核對
[*] [b]自訂貨幣圖示[/b]：舊快取或內容不符時會重新下載，不再把別處的同名檔當成已下載
[/list]
