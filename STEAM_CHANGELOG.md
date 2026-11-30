[h1]Minidoracat Economy for B42 42.22.2-0.29.0[/h1]
[i]2026-11-30[/i]

[b]English summary[/b]
[list]
[*] Servers without the companion no longer need a restart to keep trading: each world save now confirms earlier item transfers. Works as soon as the server updates.
[*] New sandbox option "World save assist (minutes)": on servers that never save the world on a timer, the mod asks for one save only when transfers wait on it. Default 10; 0 turns it off.
[*] If the companion stops mid-session, world saves take over confirming item transfers and the admin console warns about it.
[*] Fixed overlapping or cut-off text in long shop and trade messages. The "transfer limit reached" message now says what to do next.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]沒有 companion 的伺服器不用重啟也能一直賣東西與上架[/b]：世界存完檔後就會確認先前的交易、釋放額度，玩家不必重新登入（有 companion 的伺服器也一樣）；伺服器更新 MOD 後就生效。以前每位玩家在同一次開服累積 64 筆賣出、上架、拍賣或求購交貨後，要等伺服器重啟才能再轉出
[*] [b]新沙盒選項「世界存檔輔助（分鐘）」[/b]：伺服器從不定時存檔時，MOD 會在需要時請伺服器存一次整個世界，看到存檔後恢復成不定時存檔。預設 10 分鐘、更新後就生效，設成 0 就不介入
[list]
[*] 什麼時候會請求：一位玩家還沒被存檔確認的物品轉出累積到 32 筆（上限 64 的一半）、有物品轉出要等存檔才能繼續，或全服的轉出收據快滿；沒有這些情況就不會請求
[*] 兩次請求至少相隔這麼多分鐘；存檔時伺服器會短暫停頓
[*] 伺服器自己有定時存檔的不更動，照服主設定的頻率存檔
[/list]
[*] [b]管理台「系統」頁的「存檔與容量」多了存檔狀態[/b]：看得到現在由誰確認存檔、本次開服存了幾次世界、存檔時段伺服器最久停頓多久（估計值，太久會提醒從哪裡調整）、世界存檔輔助有沒有介入，以及轉出收據用了多少
[/list]

[h3]• 調整[/h3]
[list]
[*] [b]companion 中途停掉時，物品轉出不再卡到重啟[/b]：以前 companion 在開服期間停掉後，玩家累積 64 筆轉出就要等它恢復或伺服器重啟，管理台也看不出來。現在世界存檔會接手確認物品轉出，管理台總覽會提醒「companion 的確認檔沒有更新」；companion 恢復後自動改回由它確認
[*] [b]其他 MOD 的付費名額照舊[/b]：沒有 companion 的伺服器，付款當下就生效以外的名額，仍要等伺服器重啟後才生效
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]商店買賣、求購等視窗的長訊息不再疊字或被截掉[/b]：一則訊息分成好幾段時（例如「無法轉出這批物品」的原因與下一步），段落之間的文字會疊在同一行、看不清楚，超過四行的部分也直接不顯示。現在每一段都從新的一行開始，訊息太長時整段移到可捲動的說明區，一行都不會少
[*] [b]「轉出已達上限」的說明改成看得懂的話[/b]：短時間內賣給商店、上架、拍賣或交貨太多次時，訊息會直接說明是在等伺服器存檔確認、已完成的交易和錢都不會少，以及接下來該怎麼做。以前只寫「請服主確認存檔確認水位」，玩家不知道是什麼意思
[list]
[*] 伺服器會定時存檔：等下一次自動存檔後再試，不行就重新登入再試
[*] 伺服器沒有定時存檔：請服主打開「世界存檔輔助」，打開後不必重啟
[*] 只有存檔確認停用時，才要等伺服器重新啟動
[/list]
[/list]
