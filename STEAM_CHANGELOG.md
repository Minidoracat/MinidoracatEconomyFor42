[h1]Minidoracat Economy for B42 42.23.0-0.40.1[/h1]
[i]2026-12-25[/i]

[b]English summary[/b]
[list]
[*] Turning the economy off on a running server no longer loses the last few receipts. The server console tells you when they are all written.
[*] When a crash cuts off the last line of a record file, the next record now starts on its own line, so both stay readable.
[*] When the economy is turned off, the deposit, refund, reward or rental in progress is finished first. The rest wait for the next start.
[*] If the disk refuses a change to the listing settings, the file now always ends up with the settings in force.
[*] Back up the world save and the economy folder together before updating.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器開著時停用經濟系統，最後幾筆紀錄會不見[/b]：錢和物品都有到，但收據和事件紀錄少了幾筆，重開也補不回來。現在停用前會先寫完，伺服器主控台會印出寫了幾筆。
[list]
[*] 要搬動經濟資料夾的話，等主控台印出 record lines still in memory are written 再動手。
[/list]
[*] [b]紀錄檔最後一行不完整時，下一筆會黏在同一行[/b]：當機或手動編輯過檔案後可能發生，兩筆都讀不出來。現在會自動換行再寫，以前日期的檔案在開服時補好。
[list]
[*] 磁碟滿、檔案只寫進一部分時也看得出來，沒寫好的那幾筆會重新寫，另起一行。
[/list]
[*] [b]停用時，正在處理的工作可能只做一半[/b]：Discord 積分存入、求購退款、生存獎勵、租約續租、外部工具的上架決定，現在會做完手上那一件就停。其他的留到重新開服後處理，不會漏付也不會重複。
[*] [b]磁碟寫不進去時改上架設定，管理台說失敗，檔案裡卻可能是新的內容[/b]：現在檔案裡只會是目前生效的設定，伺服器會自己把檔案寫好。
[*] [b]磁碟暫時沒有回應時，其他 MOD 的付款可能入了帳卻沒有紀錄[/b]：現在會先拒絕，等磁碟恢復再處理。
[*] [b]停用後，物品的變更要重新登入才看得到[/b]：現在會照常更新。經濟系統調整過的世界存檔間隔，停用時也會還原。
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]繁中、簡中、日文的沙盒選項說明會分行[/b]：太長的說明以前會超出畫面右邊，看不到句尾。
[/list]
