[h1]Minidoracat Economy for B42 42.23.0-0.42.0[/h1]
[i]2027-01-02[/i]

[b]English summary[/b]
[list]
[*] Removing one mod from the server no longer empties the whole shop. Only that mod's items are paused, and they resume by themselves, with the same prices and limits, once the mod is back.
[*] Server owners: shop entries that use an old item name (such as farming.Something) are now marked "Item missing". Change the name to Base.Something and they resume.
[*] If a mod is removed during an auction, the winning bid is refunded and the item goes back to the seller. Buy orders for missing items can no longer be raised, so no fee is taken.
[*] Shop purchases and mail no longer hand out a vanilla item with the same name when the mod's item is missing. Mail waits until the mod is back.
[*] Two characters sharing one wallet now see the personal purchase limit update together.
[*] Other mods can now show an item's shop status and price, if they support it.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]別的 MOD 可以顯示某件物品在商店的狀況[/b]：例如直接寫出「商店在賣，120 倖存幣」「賣完了」或「還沒上架」，不用開商店查。要那個 MOD 自己支援才看得到。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器拿掉某個 MOD 之後，整間商店變空[/b]：只要有一件商品屬於那個 MOD，所有商品都會消失。現在只有那幾件暫停買賣，其他照常；把 MOD 裝回來就自動恢復，價格、限購和已經買過的份數都還在。
[list]
[*] 管理台的商店頁會標出「物品缺失」並寫明原因。
[*] 服主請留意：商品清單裡寫舊名稱的物品（例如 farming.某物）也會標成「物品缺失」，改成 Base.某物 就恢復。
[/list]
[*] [b]拍賣的物品所屬 MOD 被拿掉後，結標時得標者付了錢卻領不到[/b]：現在會退回出價，物品退給賣家，等 MOD 裝回來就能領。這段期間也不能再出價。
[*] [b]求購的物品（含替代品）所屬 MOD 都被拿掉後，加價仍會收錢[/b]：現在會擋下，不收手續費。
[*] [b]家具所屬的 MOD 被拿掉後，還能把背包裡的那件家具拿去刊登，取消後卻領不回來[/b]：現在不收，也不會扣刊登費。
[*] [b]兩個角色共用一個錢包時，其中一個買滿個人限購，另一個的商店仍顯示可以買[/b]：現在會一起更新。
[*] [b]MOD 被拿掉後，可能拿到另一件同名的原版物品[/b]：以前買東西或領信時，會把缺少的物品換成原版裡同名的那一件；現在會留在信箱，等 MOD 裝回來再領。
[/list]
