<!-- 指南網址：https://steamcommunity.com/sharedfiles/filedetails/?id=3817846538 -->
<!-- Steam guide source (English): the full reference for this mod; the Workshop description only summarizes. Format and sync: pz-family-docs/release.md「完整說明：Steam 指南」 -->
<!-- 標題：📖 Economy Mod Guide: Player Features, Server Setup & Administration -->
<!-- 摘要：Illustrated guide to the Minidoracat Economy mod: wallet, transfers, terminals, shop, market, auctions, buy orders, mailbox, rewards and radio for players, plus deployment, the admin panel, server settings, permissions, player identity, companion and asset reconciliation for server owners. -->
=== 🚀 Quick start
[b]繁體中文版：[/b][url=https://steamcommunity.com/sharedfiles/filedetails/?id=3817846479]經濟系統 MOD 完整說明[/url]

The mod on Steam Workshop:
https://steamcommunity.com/sharedfiles/filedetails/?id=3801482125
[olist]
[*] [b]Open the Economy Center[/b] with the "[" key (rebindable in Key Bindings) or the money pouch icon in the family toolbar. A number on the icon counts items waiting in your Mailbox; a red dot means nothing is waiting there but your daily check-in is ready.
[*] [b]Find a terminal[/b]: by default you can browse and claim daily rewards from anywhere, but trading needs a terminal nearby. When you see [b]Guide me[/b], press it and follow the golden arrow.
[*] [b]Trade at a terminal[/b]: to trade, list or claim items, walk up to a map ATM or an admin-built terminal and right-click [b]Use economy terminal[/b].
[*] [b]Daily reward[/b]: claim your daily online reward on the Rewards page to start earning Survivor Coins.
[*] [b]Buy and sell[/b] in the shop, market or auctions. Shop and market purchases are handed to you directly; if they don't fit, confirm once more and the whole order goes to your Mailbox. If you win an auction while at a terminal and have room, you get the item right away; otherwise it waits in your Mailbox, which you can open at any terminal.
[/olist]
[b]Server owners[/b]: installation, permissions and external tools start at "⚙️ Deployment checklist".
=== 🧰 Wallet
{{img:01-economy-center-wallet-en.jpg}}
[list]
[*] [b]Two currencies[/b]: the top of the window shows the available and reserved amounts of each; the server can rename them and change icons.
[*] [b]Player ID[/b]: your login account (not your character name) sits at the bottom of the navigation rail, red while unverified; click it to open the full account name and copy it, and give it to an admin when you need help.
[*] [b]Legacy aliases[/b]: earlier merges show both the wallet account and your current login.
[/list]
[h3]Statement[/h3]
[list]
[*] [b]Sorting[/b]: click the Time or Amount column header.
[*] [b]Note[/b]: transfer fees and the sales tax taken on a sale follow the note; market and auction trades name the item.
[*] [b]Card[/b]: click any line to open it; the transaction ID sits under Technical info.
[*] [b]Slot payments[/b]: read "Entitlement purchase/renewal/refund" with the product name.
[/list]
[h3]Balance details and This month[/h3]
[list]
[*] [b]Balance details[/b]: can be read and copied in full.
[*] [b]This month[/b]: below it, this month's income and spending by type, with totals and shares.
[*] [b]How it counts[/b]: only this month's statement lines already loaded, on the available balance: a bid hold counts as spending, its refund when outbid as income.
[/list]
[h3]Slots[/h3]
[list]
[*] [b]Switch[/b]: the top of the wallet switches between Statement and Slots.
[*] [b]What it lists[/b]: the slots you bought or rent in other mods: how many you can use per product, how many are bought and rented, each lease's end and auto-renew.
[*] [b]History[/b]: the last 20 purchases, renewals and refunds; click one for its card.
[/list]
=== 🧰 Player transfers
A server option; it only appears once the server allows it.
{{img:transfer-en.gif}}
[i]Enter the recipient and amount; the fee and total charged are shown before you confirm.[/i]
[list]
[*] [b]How to send[/b]: press Transfer on the wallet page, pick an enabled currency, fill in the recipient, amount and note, press Next, check it and send.
[*] [b]At a terminal[/b]: by default it only works at a terminal or ATM.
[*] [b]Fee[/b]: paid by the sender on top of the amount.
[*] [b]Recipient[/b]: the box lists online players and recent recipients; for offline players type the full account name, matching case.
[*] [b]After sending[/b]: the statement records it as Sent and Received, and the recipient is notified if online. [b]Transfers cannot be undone[/b].
[*] [b]No reply (timed out)[/b]: check your statement first to see whether it was sent. Pressing confirm again in the same window without changing anything never charges twice; closing the window and filling it in again is a new transfer.
[*] [b]Limits[/b]: per-transfer and daily limits, and how many days a new account waits before sending, are set by the server.
[/list]
=== 🧰 Economy terminals
[list]
[*] [b]Map ATMs[/b]: vanilla floor and wall ATMs work within 2 tiles on the same floor, no registration needed (the server can turn this off).
[*] [b]Custom terminals[/b] (machine, catgirl or supported cabinets): registered by an admin as an ATM or a trade station; only trade stations have the market radio.
[*] [b]One shared market[/b]: list at station A, someone buys at station B, you collect at station C. The server sets the rules for remote use.
[/list]
[h3]Guide me[/h3]
{{img:nav-atm-en.gif}}
[i]Press Guide me and follow the golden arrow by your feet. Once you are next to the ATM, you can trade (the walk is sped up).[/i]
[list]
[*] [b]When you see Guide me[/b]: away from terminals, as long as at least one terminal or ATM is known. The bar also says when the nearest one is on another floor.
[*] [b]Stopping[/b]: the arrow goes away on arrival, or when you press Stop.
[*] [b]Without remote opening[/b]: the hotkey or toolbar icon outside a terminal points the arrow at the nearest known one instead.
[/list]
[h3]Terminals and ATMs on the map[/h3]
[list]
[*] [b]Known ATMs[/b]: the server remembers map ATMs in areas it has loaded and counts them among the nearest places; the more ground players cover, the more ATMs it knows.
[*] [b]With MiniMap[/b]: the minimap and world map show registered terminals and known ATMs, with the guide target highlighted.
[*] [b]Without MiniMap[/b]: the guide target is circled on the vanilla world map and minimap.
[*] [b]Map icon settings[/b]: with the latest MiniMap, the minimap gear's [b]Map Display Settings[/b] has an [b]Economy Center[/b] category under Add-ons: turn terminal and ATM icons on or off separately for the minimap and the world map, and change their size.
[*] [b]Guide target[/b]: not affected by these settings; it is always drawn.
[/list]
[h3]Protection[/h3]
[list]
[*] [b]Machine and catgirl terminals[/b]: cannot be destroyed by zombies, weapons, animals or fire.
[*] [b]Cabinets and map ATMs[/b]: only terminal admins can remove registered cabinets. By default only they can remove map ATMs too; the server owner can open that to every player.
[*] [b]Not covered[/b]: map ATMs are not protected from fire, explosions or removal by other mods, and ATMs already removed are not put back; registered vanilla cabinets can still burn.
[/list]
=== 🧰 System shop
{{img:shop-buy-en.gif}}
[i]Open the terminal, pick the canned corn, press Max to fill in the quantity and confirm to pay; once today's lots are gone it shows "Sold out".[/i]
[list]
[*] [b]Fixed prices[/b]: buy at fixed server prices, with per-player or server-wide daily limits.
[*] [b]Limited restocks[/b]: some products with a server-wide limit arrive in several batches a day, at unannounced hours. The card only says how many you can buy now and how many you bought today; "More will arrive today; the time is not announced" means there is more to come.
[*] [b]Per-player limit[/b]: a product with a server-wide limit may also limit how many one player buys per day. Once you reach it, wait for the daily reset.
[*] [b]Restock notices[/b]: a notice appears at the top right when limited products arrive, at most one every 30 minutes. To stop them, turn off [b]Limited-stock restock notices[/b] in Preferences.
[*] [b]Buying and selling[/b]: at a terminal, right-click "Use economy terminal", open Shop and press the product's buy button; sell back with Sell on the card (rows that are buyback only carry the Sell button themselves).
[*] [b]Quantity[/b]: type it in or press Max; the server owner sets how many units one order may carry (default 10), and one order holds at most 100 pieces.
[*] [b]Currencies[/b]: Survivor Coin and Cat Coin sell and buyback prices are set per entry; each trade uses the currency you choose, and [b]no quote never means free[/b].
[/list]
[h3]Selling back (buyback)[/h3]
[list]
[*] [b]As good as new[/b]: when buyback is enabled you can sell items as good as new back to the server.
[*] [b]Food[/b]: it must be a full portion, not rotten and not poisonous; fertilized eggs are refused. Cooked, burnt, frozen or stale is fine.
[*] [b]Scheduled buyback[/b]: the server owner can choose when each product opens for buyback and how many lots open each time, for example a daily limit of 40 lots in two batches of 20. The shop shows the next time and lot count. Unused lots carry over until the daily reset; neither your coin allowance nor the server's refreshes between batches. Products without a schedule stay open all day.
[*] [b]Daily random buyback[/b]: the server owner can also set ranges for batches per day and lots per batch, a time window and a minimum gap, for example 3 to 5 batches of 5 to 15 lots, at least 120 minutes apart. Each product gets one schedule per day for the whole server, and restarting does not reroll it. After saving, admins can reopen the product's schedule to see today's draw.
[*] [b]Sell window[/b]: see how many lots the shop can still take and how many you can sell from your main inventory. Fixed schedules show the next opening time. Random schedules only say whether more lots will open today. The window also lists rejected items and why.
[*] [b]Radios and maps sell in lots[/b]: radios and walkie-talkies sell one lot at a time (same tuned channel and saved channels), maps one area at a time; sell the rest afterwards. New radios mostly differ from each other, so they sell one by one.
[*] [b]Buyback only[/b]: an entry the admin took off sale but still buys back shows "Buyback only" with its buyback price: you can sell it, not buy it.
[/list]
[h3]Name on delivery[/h3]
[list]
[*] Some entries have a name set by the server (for example a loot box renamed by another mod); the item you get carries it, and it sells back to the same entry.
[/list]
=== 🧰 Player market
{{img:03-market-browse-en.jpg}}
[h3]Listing and browsing[/h3]
[list]
[*] [b]List[/b]: at a terminal, press List an item (top right) to sell from your bag at a fixed price; identical items can go in one lot.
[*] [b]Buying and cancelling[/b]: click a row to open its card; the Buy or Cancel listing button is on it.
[*] [b]Search[/b]: one search box finds items and sellers; item names work in your game language or in English. Sellers are suggested as you type; pick one to see only that seller's listings. Auction, auction history and buy-order search work the same way.
[*] [b]Fees[/b]: by default listing costs 2% of the price, not refunded, and the seller pays a 5% sales tax when it sells. Both round up, and the server owner can change them. Unsold listings return to your mailbox when they expire.
[/list]
[h3]Listing requests[/h3]
{{img:14-listing-requests-en.jpg}}
[list]
[*] [b]Request an item type[/b]: for items whose category alone is closed, while the server accepts requests (on by default). Unequip the item, put it directly in your main inventory, then at a terminal open Market > Listing requests > Request from backpack. You keep the item and pay nothing. Each account can have 5 requests pending.
[*] [b]Support and follow[/b]: one pending request per item type, server-wide. Its author counts as the first supporter. You can support up to 20 other requests without owning the items. Withdrawing support does not cancel a request. Popularity never grants approval.
[*] [b]Results[/b]: the market shows progress and counts. Participants get a new result indicator. Approval allows the type, but you still have to list the item. After a rejection, everyone must wait 7 days to request that type again unless an admin opens it sooner.
[/list]
[h3]Drag in or right-click[/h3]
{{img:list-item-en.gif}}
[i]Drag a Firefighter Axe into the market window, let go and enter a price to list it; the last 30 days' market price is shown below.[/i]
[list]
[*] [b]Drag items in[/b]: drag an item from your bag, a bag you carry, a container or the floor onto the market, auction or shop page of the Economy Center and let go to list, auction or sell it.
[*] [b]Items outside the top level of your main inventory[/b]: are moved there first with the vanilla action.
[*] [b]Item right-click "Economy"[/b]: "List on the market", "Start an auction", and "Sell to the shop" for items the shop buys back. Unavailable entries are greyed out and explain why on hover.
[*] [b]Heavy items[/b] such as generators can be listed, auctioned or sold while held in both hands; a standing generator's right-click menu has the same entries and picks it up with the vanilla action first.
[/list]
[h3]Market price[/h3]
[list]
[*] When you list or start an auction, the price step shows what the same item sold for in the last 30 days (number of sales, median per piece, lowest to highest price).
[*] The server works this out about 3 minutes after it starts and every 6 hours after; until then it reads "Market price data is being prepared".
[/list]
[h3]Item names and special items[/h3]
[list]
[*] [b]Original names stay with the item[/b]: names the game gives an item (book titles, magazine and newspaper titles, photos, the name on a badge or dog tag, engraved rings and so on) are kept when listed; the row reads "Magazine (original title)" and the buyer gets that very copy.
[*] [b]Names given by other mods[/b] (such as loot box names): show as "Custom name: ...".
[*] [b]Kept out of the economy[/b]: some mods keep their items out; the picker says "This item can't be traded through the Economy (set by another mod)" and the item stays in your bag at no charge.
[*] [b]Every piece is different[/b] (such as a capsule holding a vehicle): these list on the market and at auction one per listing, the buyer gets that very piece with everything inside, and the row shows the mod's description. They can't be used in buy orders or sold to the shop.
[/list]
=== 🧰 Auction house
{{img:04-auction-en.jpg}}
[list]
[*] [b]Create[/b]: choose a starting price and duration: pick 1 to 72 hours or type a custom number of minutes (1-72 hours by default; the server can change the range).
[*] [b]Bids[/b]: your bid is held until someone outbids you. Once there is a bid, the seller can't cancel the auction.
[*] [b]Fees[/b]: same rates as the market. The listing fee is taken from the starting price, the sales tax from the winning bid.
[*] [b]End[/b]: the winner gets the items and the seller gets the price after tax. With no bids, the items go back to the seller.
[/list]
[h3]Auction card[/h3]
{{img:13-auction-card-en.jpg}}
[list]
[*] Click a row to open its card; Bid, Raise and that auction's bid history are on it.
[/list]
=== 🧰 Buy orders
[h3]Creating a buy order[/h3]
{{img:buy-order-en.gif}}
[i]Any of three kinds of axe, durability at least 50%, 150 each; the lines below show how much is held and the listing fee.[/i]
[list]
[*] [b]Where[/b]: at a terminal open Buy orders, then Create buy order. Pick the item and quantity (up to 50).
[*] [b]Several types[/b]: after picking the item, press "+ Also accept..." to add more; click a type's tag to remove it. Up to 10 types per order, all at the same price and condition.
[*] [b]Condition[/b]: Any condition, New only, or Min. durability; for tools with a head, such as axes, the lower of the body and the head counts.
[*] [b]Payment options[/b]: up to three. Each currency can be used once, at a price each; barter takes one kind of item from your bag, at so many per unit. Items per unit times the quantity wanted can't exceed 50 or the number you have.
[*] [b]Held at creation[/b]: payment coins are held at once and payment items are taken from your main inventory.
[*] [b]Listing fee[/b]: each coin option pays the market listing fee once; item options are free.
[*] [b]Mailbox and limits[/b]: an open buy order takes one mailbox slot; how long it runs and how many you may have open depend on the server.
[/list]
[h3]Delivering[/h3]
[list]
[*] [b]Deliver[/b]: a seller opens an order on the Browse tab of Buy orders at a terminal, picks one payment option and delivers, in parts if they like. If a name is shortened, select that group to see the full name and condition.
[*] [b]Orders for several types[/b]: any type on the list counts, one type per delivery. The details list every type, and searching for any of them finds the order.
[*] [b]Tax[/b]: coins pay the market sales tax; items do not.
[*] [b]Mailed[/b]: delivered goods are mailed to the buyer, even if the buyer is offline or their mailbox is full.
[/list]
[h3]Asks and raises[/h3]
[list]
[*] [b]Ask more[/b]: if the price is too low, a seller can press Ask more on a coin option with a price each, a quantity and a note (up to 64 characters); it costs nothing and holds no items.
[*] [b]Buyer's answer[/b]: the buyer is told and can Raise to this or Ignore.
[*] [b]Raise[/b]: only goes up, applies to every seller, tops up the held money, and the extra amount pays the listing fee rate.
[*] [b]Limit[/b]: at most 10 asks per order, one per seller.
[/list]
[h3]Closing and records[/h3]
[list]
[*] [b]Closing[/b]: an order ends when it is filled, cancelled or expired. Unused held money goes back to your wallet, payment items are mailed back, and the listing fee is not refunded.
[*] [b]Your own order[/b]: you cannot deliver or ask on it.
[*] [b]Records[/b]: the History tab, Market - History, the wallet statement and the mailbox all show them.
[/list]
=== 🧰 Mailbox
{{img:10-mailbox-en.jpg}}
[list]
[*] [b]What arrives[/b]: purchases and auction wins that weren't handed to you directly, cancellations and returns, and goods delivered to your buy orders. At a terminal, claim one by one or with "Claim all".
[*] [b]Returns after a rollback[/b]: the server keeps a record of items returned by the server or an admin until you claim them. Collect them from your mailbox as usual.
[*] [b]Bag too full[/b]: the pieces that fit are handed over and the rest waits in the letter until you make room; the message gives each piece's weight and how much room you need.
[*] [b]Heavy items[/b]: skip the bag: one per claim, straight into both hands. If your hands already hold a heavy item, the letter waits until you put it down.
[*] [b]Death[/b]: unclaimed items survive your character's death.
[*] [b]Limit[/b]: unclaimed mail, your listings, auctions and open buy orders all take mailbox slots. When it's full you can't buy or bid, even if your bag has room; claim some mail first.
[/list]
=== 🧰 Rewards, seasons and leaderboards
{{img:reward-claim-en.gif}}
[i]Once you have been online long enough, press Claim and the coins are yours.[/i]
[list]
[*] [b]Daily online rewards[/b]: unlock with connected time that day; how many, the thresholds and the amount of each claim are set by the server (for example 30 for the first claim, then 20 each). Collecting late never delays the next one.
[*] [b]Reminder[/b]: a gold "Ready" beside Rewards means one can be claimed.
[*] [b]Login streak[/b]: a day counts once your online time reaches the first check-in threshold, claimed or not. A day the server was up long enough without you reaching it resets the count; days the server was down or the daily check-in was off never break it. It is a record only, with no extra rewards; admins see it on the player page.
[*] [b]Survival milestones[/b]: paid automatically, once per milestone per account per season, from one character's survival this season.
[/list]
[h3]Leaderboards[/h3]
{{img:11-leaderboard-en.jpg}}
[list]
[*] [b]Monthly spending board[/b]: shown first when you open Leaderboards; per currency, who paid the system the most this month: shop purchases, listing and auction fees, sale tax, transfer fees and other mods' charges. Money between players and transfer principal do not count; entitlement refunds are taken back.
[*] [b]Spending badges[/b]: 500, 1,500 and 3,000 this month show a bronze, silver or gold badge next to the name, for show only, with no rewards. It resets on the first reward day of each month; in the month a server first updates to a version with this board, only spending after the update counts.
[*] [b]Holdings board[/b]: ranked per currency. The server can turn off this board alone.
[*] [b]Amounts[/b]: on the holdings and spending boards only your own amount is shown exactly by default; admins can make other players' amounts public.
[*] [b]Survival board[/b]: the longest single life this season, lives not added together; finished seasons can be browsed.
[/list]
=== 🧰 Market radio
A server option.
{{img:market-radio-en.gif}}
[i]Pick "Market Radio" from the channel list and press Tune in; the next broadcast shows a text summary of the newest listings.[/i]
[list]
[*] [b]Broadcasts[/b]: trade stations can broadcast text market summaries (listings, sellers, newest items), shown in your own game language.
[*] [b]Listening[/b]: turn on a radio, walkie-talkie, world radio or car radio, pick "Market Radio" from the presets and press tune. It doesn't take one of your own presets. If it's not on the list, that device can't reach the frequency; too far away and you won't receive it.
[*] [b]Voice pickup[/b]: [b]off by default[/b]; the server has to turn it on. For its range and limits see "Terminal and market radio settings".
[/list]
=== 🧰 Interface and controls
[list]
[*] [b]Cards[/b]: in a wide enough window the card sits on the right and follows the arrow keys; in a narrow window or with a large font it opens floating instead, movable and copyable.
[*] [b]No misclicks[/b]: the row itself never buys, cancels or bids, so use the buttons on the row or the card; the shop's Sell, the auction's History and a buy order's Ask more and Ignore are on the card.
[*] [b]Technical info[/b]: item codes and IDs sit at the bottom of the card.
[*] [b]Rules[/b]: the full rules (rates, limits, reset times, how things are calculated) sit under each page's Rules button (top right).
[*] [b]Keyboard and controller[/b]: every page works with the keyboard (Tab switches areas, arrows pick rows, Enter opens details, Esc closes a floating card; a card on the right side follows the pick and needs no closing) and a controller (A confirms, B goes back, LB/RB switch tabs).
[*] [b]Remembered[/b]: window position, size and preferences are remembered.
[/list]
[h3]List or grid[/h3]
[list]
[*] [b]Switch[/b]: the Shop, the Market's Browse page and the Auction's Browse page have List | Grid in the toolbar above the list; List is the default, and each page remembers your choice.
[*] [b]Grid[/b]: one large icon per item; click a tile to open its card, and buy, bid or sell back from the card.
[*] [b]Everything else stays[/b]: search, category, currency and sort work the same in both views; My listings, My auctions and the History pages stay lists.
[*] [b]Keyboard and controller[/b]: the arrow keys move between tiles, and Enter or A opens the card.
[*] [b]In the options[/b]: [b]Shop: show as a grid[/b], [b]Market browsing: show as a grid[/b] and [b]Auction browsing: show as a grid[/b] under Options > MODS > Minidoracat Economy are the same settings.
[/list]
[h3]Hide the Economy Center button[/h3]
[list]
[*] [b]Hide it[/b]: untick [b]Show Economy Center button[/b] under Options > MODS > Minidoracat Economy and apply. The money pouch icon (a floating button without the toolbar) disappears and stays hidden after rejoining; tick it again to bring it back.
[*] [b]While hidden[/b]: open the Economy Center with its hotkey, rebindable under Options > Key Bindings (default "[" key).
[/list]
=== 🧰 Paid slots for other mods
[list]
[*] [b]Buy or rent[/b]: supporting mods (Vehicle Manager first) let you buy permanent or rent periodic extra slots with economy currency.
[*] [b]Auto-renewal[/b]: off by default; it needs your consent and can be cancelled anytime.
[*] [b]Plan changes[/b]: if the host changes the rent, currency or days per period, stops rentals or turns auto-renew off, your auto-renew pauses and you get a notice, another before the end, and one at every login while it stays paused. Agree again (or renew by hand) before grace ends to keep it, otherwise the lease ends with nothing charged.
[*] [b]Frozen[/b]: if the server removes the mod that provides your slots and that mod supports freezing, your rental shows as frozen and its time stops, with no rent charged; once the mod is back it continues from the time it had left.
[*] [b]Your slots[/b]: see Slots under "Wallet".
[/list]
=== ⚙️ Deployment checklist
[b]Dedicated multiplayer servers only; single-player and Host / co-op are not supported.[/b]
[olist]
[*] [b]Enable the mods[/b]: MinidoracatUIFor42 and MinidoracatEconomyFor42, UI Library first (Workshop IDs 3789836701 / 3801482125). UI Library needs API rev 11 or later; with an older one the economy interface won't open.
[*] [b]Same versions[/b]: keep server and all clients on the same versions; fully restart both after each update.
[*] [b]World saves[/b]: set a suitable world save interval and always shut down normally; with an interval of 0, this mod's World save assist asks the server for one save when a player's item transfers near their limit (see "World saves and companion").
[*] [b]companion (recommended)[/b]: deploy it on the server host for more reliable save confirmation and paid slots without waiting for a restart. Item transfers still get confirmed without it.
[*] [b]Recommended: JavaPatch[/b]: dedicated servers should also install [url=https://github.com/Minidoracat/MinidoracatJavaPatchFor42]MinidoracatJavaPatchFor42[/url], which strengthens server-side validation of item data; see its README for installation.
[*] [b]Review settings[/b]: in game, press Admin in the Economy Center to open [b]Economy Administration[/b] (it opens on Overview) and review each Settings tab and the authorized roles.
[/olist]
=== ⚙️ Admin overview
{{img:08-admin-overview-en.jpg}}
[h3]Needs attention[/h3]
[list]
[*] [b]Only problems[/b]: assets to reconcile, inconsistent legacy records, save confirmation, ledgers, shop catalog, whitelist, held listings and auctions, conservation gaps.
[*] [b]Straight to the fix[/b]: each has a button to the page that fixes it. Red counts in the sidebar are assets to reconcile and legacy records to check.
[/list]
[h3]Last 7 days and currencies[/h3]
[list]
[*] [b]Scope[/b]: system issuance only (not integrations, external point deposits or admin adjustments).
[*] [b]Click a day[/b] for that day's transactions, or Full report for Reports.
[*] [b]Currencies at a glance[/b]: the Full supply table has the complete figures.
[/list]
=== ⚙️ Reports and transactions
{{img:12-admin-reports-en.jpg}}
[h3]Reports[/h3]
[list]
[*] [b]Where[/b]: Money and audit - Reports, read-only roles included.
[*] [b]Period and currency[/b]: 7 days, 30 days, this season or a custom range (up to 60 days, counted in reward days), plus a currency.
[*] [b]The five cards on top[/b]: compared with the previous period of the same length.
[*] [b]Scroll down for[/b]:
[list]
[*] totals by source
[*] top items (trades, value, median per piece, price range, 14-day trend)
[*] shop sales (shares sold, revenue, days sold out, buyback cap used)
[/list]
[*] [b]Click a bar, a source or an item[/b] to open the matching transactions.
[/list]
[h3]Where the numbers come from[/h3]
[list]
[*] [b]Daily figures[/b]: kept 60 days, anonymous numbers only; today and incomplete days are hatched.
[*] [b]Top items, prices and active traders[/b]: the server works them out from the last 30 days of event files, about 3 minutes after it starts and every 6 hours after, or on Regenerate (at most once a minute); they are rebuilt after a restart. The market price players see when listing is this same result.
[/list]
[h3]Transactions[/h3]
[list]
[*] [b]Totals row[/b]: covers every matching record (not just the 200 listed, rolled-back ones excluded).
[*] [b]Each line[/b]: the second line reads "payer -> payee · fee or tax".
[*] [b]Record card[/b]: lists every posting with balances before and after, with shortcuts to one account's or one item's transactions.
[/list]
=== ⚙️ Server settings and buy orders
[list]
[*] [b]Live changes[/b]: rewards, admin limits, coins and deposits, system shop, market, auctions, market radio, player transfers, seasons and more are changed live under Economy Administration - Settings, and every change is audited.
[*] [b]Per-claim check-in amounts[/b]: amounts separated by semicolons, for example 30;20 pays 30 for the first claim and 20 for every later one; the last number keeps applying. Empty means every claim pays "Daily check-in amount", and that amount at 0 still turns the check-in off. The settings page does not take an empty value; press "Reset" to go back to the sandbox file's value.
[*] [b]A wrong list[/b]: if any item of the list in the sandbox file breaks the rules (over 1,000,000, 0, a fraction, an empty item or more than 24 items), the daily check-in is off as a whole and the server log gets one line, never part of the list; days it is off never break anyone's login streak.
[*] [b]Leaderboard switches[/b]: "Public leaderboards" is the master switch for every board; "Public holdings leaderboard" turns off the holdings board only, while the survival and monthly spending boards stay; "Leaderboard shows other players' amounts" applies to both the holdings and spending boards.
[/list]
[h3]Buy orders[/h3]
[list]
[*] [b]Per player[/b]: Settings has "Max buy orders per player" (0-50, default 5, 0 = players cannot post).
[*] [b]Market options reused[/b]: duration, listing fee, sales tax and the price limits come straight from the market options; there are no separate ones.
[*] [b]Server limit[/b]: at most 500 buy orders at once; when full, players see "The server has no room for more buy orders".
[/list]
[h3]Admin "Buy orders" tab[/h3]
[list]
[*] [b]Where[/b]: Market and shop; search by item or buyer and see each order's payment options and held amounts.
[*] [b]Force cancel[/b]: needs a reason and leaves an audit entry; held money and items go back as usual and the buyer is notified.
[*] [b]Refund failed[/b]: the order stops taking deliveries, the server retries every minute, and Needs attention on the Overview reminds you.
[*] [b]Counter-offer notes[/b]: not kept in the world save; they live only in wanted-memos.json in the server economy data folder (see Root folder on the System page; a 0-byte file after clearing notes is normal), so backing up that folder backs them up too.
[/list]
=== ⚙️ Shop entries
{{img:09-admin-shop-editor-en.jpg}}
[h3]Shop catalog and Listing whitelist[/h3]
[list]
[*] [b]Files[/b]: catalog.json (shop) and whitelist.json (Listing whitelist) live in the server economy data folder (see Root folder on the System page); panel edits are written back and pushed to online players.
[*] [b]Hand edits[/b]: the server takes a saved file in by itself within about half a minute, no restart needed; for the catalog and the whitelist, press Reload on the matching page to apply it at once. A file with a mistake leaves the current settings in place and the page shows why.
[*] [b]Daily issue cap of other mods[/b]: change it on the Integration sources page, or edit source-caps.json in the same folder; it applies about half a minute after you save, without a restart. If the file has a mistake the caps in force stay and the overview page says why.
[*] [b]Independent[/b]: adding a shop entry does not loosen the player market's listing rules.
[*] [b]Drag and right-click[/b]: drag an item from your bag onto the admin Shop page to create an entry, or onto the Listing whitelist page to pick it for a rule; the item right-click "Economy" menu has "Add as a shop item" and "Add a whitelist rule" too.
[/list]
[h3]Managing entries[/h3]
[list]
[*] [b]Delete[/b]: one at a time or several at once; entries leave the catalog only after you give a reason, and sent mail and transaction records are kept.
[*] [b]Re-adding[/b]: the same ID continues its purchase counts.
[*] [b]Custom categories[/b]: the category list ends with "Custom category..."; pick it and type a new category name in the box under it (single or batch edits). A name equal to a built-in category's goes under that built-in; players' shop filter shows the name exactly as typed.
[*] [b]Delisting[/b]: only stops sales: also turn off buyback, or delete the entry, to retire it.
[*] [b]Item missing[/b]: when an entry's mod is not loaded, or its item name is mistyped, only that entry is marked "Item missing". Its sales and buyback are paused and players do not see it in the shop; everything else keeps selling. Put the mod back and restart the server: it resumes by itself with the same price, limits and purchase counts.
[*] [b]Old item names[/b]: an entry in catalog.json that uses an old name (such as farming.Something) is marked "Item missing" too; change it to Base.Something and it resumes.
[*] [b]Mail and trades with a missing item[/b]: mail stays in the mailbox until the item is back; market listings can't be bought and nothing is charged; auctions take no more bids, and when they end the bid is refunded and the item goes back to the seller; a buy order whose items are all missing can't be raised, but can be cancelled for a refund.
[*] [b]Sale restock[/b]: with the "Server-wide" limit scope and a daily amount set, you can switch "Sale restock" to "Daily random": choose the batches per day, the lots per batch, a time window and a minimum gap, and the day's amount goes on sale in batches; what is left stays until the daily reset. Reopen it after saving to see today's actual restocks. Restarting on the same day does not reroll them.
[*] [b]Per-player limit[/b]: with the "Server-wide" scope you can also limit how many each player buys per day; 0 means no limit. Without it, one player can buy a whole batch.
[*] [b]Restock notices[/b]: Settings - System shop - "Shop restock notices" turns the notices off for everyone (on by default).
[*] [b]Entry cap[/b]: under Settings - System shop (default 200, up to 1000).
[*] [b]Units per order[/b]: how many units a player may buy or sell back at once, under Settings - System shop (default 10, up to 100); one order holds at most 100 pieces, so entries with more pieces per unit allow fewer units.
[*] [b]Buyback[/b]: under Settings - System shop turn on "System buyback enabled" (off by default), then enable buyback on the entry and set its buyback price. For what it accepts, see "Selling back" under "System shop".
[*] [b]Daily buyback limits[/b]: for each currency, both the per-account and the server-wide limit must be above 0. Survivor Coin defaults to 500 per account and 20,000 server-wide; both Cat Coin limits default to 0, so raise both to buy back in Cat Coins.
[/list]
[h3]Name on delivery[/h3]
[list]
[*] [b]What it does[/b]: an entry can carry a name (up to 48 characters) that the bought item gets; the shop row shows it first with the item's own name below, and items with that name sell back to the entry. Leave it empty for the item's own name.
[*] [b]Filled in for you[/b]: dragging a renamed item (such as a loot box renamed by another mod) onto the Shop page, or adding it from its right-click menu, fills the name in.
[*] [b]Liquid containers[/b] (water bottles, gas cans): cannot have one; the game always shows the container and its liquid there.
[/list]
[h3]Shop drafts sent by other mods[/h3]
[list]
[*] [b]Source[/b]: supporting mods (such as the Map Watch mod) can hand their items to the Shop page.
[*] [b]One draft at a time[/b]: when an admin presses that mod's listing button, the admin panel opens on the Shop page and each item the shop does not sell yet becomes a new entry draft: fill in the price and press Apply changes to list it and open the next, or Cancel to skip it.
[*] [b]No duplicates[/b]: items already in the shop are skipped; the page lists what was skipped.
[*] [b]Drafts only[/b]: it never lists or prices anything by itself; players without admin rights get nothing.
[/list]
=== ⚙️ Listing whitelist
[h3]Bulk changes and review[/h3]
{{img:15-admin-review-en.jpg}}
[list]
[*] [b]Categories[/b]: choose open or close, then select categories individually or across all matching pages. Paging keeps your selection; changing filters clears it. Preview before applying. Item exceptions remain intact. Categories with missing information or weapon parts cannot be opened in bulk.
[*] [b]Item requests[/b]: requests and review are on by default. Sort by wait time or support, select up to 20 types and check their full codes before approving or giving a rejection reason. Refresh if someone else acted first.
[*] [b]Pause requests[/b]: switching off enabled stops new requests and support. It does not waive approval.
[*] [b]Skip review[/b]: turn off requireApproval to let players list or auction eligible items directly. This pauses new requests and support without resolving existing cases or changing the whitelist, shop or buy orders. Turn review back on to restore the original rules for new listings.
[*] [b]Restrictions[/b]: exclusions, blocks by other mods and item state checks still apply. Rejecting a request does not ban the item. Use exclusions to keep it off the market.
[*] [b]Outside the game[/b]: read listing/requests.json for all pending cases and the last 30 days of results. No extra software is required. External decisions (external) are off by default. Check the matching receipt to confirm a decision took effect. Give the reviewer write access to listing/decisions/ only, not listing/ or the settings file.
[*] [b]Settings[/b]: the admin panel writes to listing/settings.json. You can also edit the three true/false values there. Keep realm unchanged. The server checks every 30 seconds and confirms changes 2 seconds later. Invalid files leave the previous settings in effect.
[/list]
[h3]Categories closed by default[/h3]
[table]
[tr][th]Items[/th][th]Categories to open[/th][/tr]
[tr][td]Clothing[/td][td]Clothing, ProtectiveGear, Accessory[/td][/tr]
[tr][td]Bags[/td][td]Bag, Container[/td][/tr]
[tr][td]Keys[/td][td]Security[/td][/tr]
[tr][td]Picked-up furniture[/td][td]Furniture[/td][/tr]
[tr][td]Pocket watches[/td][td]Memento[/td][/tr]
[tr][td]Maps[/td][td]Cartography[/td][/tr]
[/table]
[list]
[*] [b]Open by default[/b]: the categories holding placed alarm clocks (Household), hollow books (Literature) and the few movables in Camping, Gardening and Material; exclude them in the whitelist if you don't want that.
[*] [b]Never listable[/b]: live animals and annotated maps (stash maps), whatever the whitelist says. Plain maps can be traded once their category is open, but markers a player drew on them don't go along; the Economy Center warns once before a map is sent.
[*] [b]Empty first[/b]: bags and key rings must be empty.
[/list]
[h3]Items marked by other mods[/h3]
[list]
[*] [b]Kept out of trading[/b]: a mod can keep its item types out of every player trade (listing, auction, buy orders, selling to the shop) regardless of the whitelist; shop deliveries and mail still work.
[*] [b]Every piece is different[/b]: a mod can also register such items (such as a capsule holding a vehicle): they trade one per listing on the market and at auction with their contents, ignore whitelist category rules, but types you exclude still can't be listed; buy orders and shop buyback always refuse them.
[*] [b]Mod not loaded[/b]: mail carrying such an item stays in the mailbox until it is.
[/list]
=== ⚙️ Player transfer settings
[list]
[*] [b]Off by default[/b]. Settings - Player transfers has:
[list]
[*] the master switch
[*] sending away from a terminal or ATM (off by default)
[*] the fee (default 5%, paid by the sender on top and burned in full)
[*] per-transfer minimum and maximum, and a daily sending limit per player
[*] the wait before new accounts can send (default 3 days; accounts that existed before the update are exempt)
[/list]
[*] [b]Currencies[/b]: besides the master switch, enable each transferable currency on the Currencies page; currencies that external points (Discord, for example) can be exchanged into show a reminder.
[*] [b]Other mods[/b]: other mods can transfer for players too, but each one must be allowed separately on the Integration sources page.
[/list]
=== ⚙️ Terminal and market radio settings
{{img:06-terminal-menu-en.jpg}}
[h3]Map ATMs[/h3]
[list]
[*] [b]Two settings[/b]: Settings - General has "Use map ATMs as terminals" (on by default) and "Allow players to remove map ATMs" (off by default); they are independent.
[*] [b]Protection scope[/b]: see "Protection" under "Economy terminals".
[*] [b]Removed ATMs[/b]: skipped when a player loads that square.
[/list]
[h3]Custom terminals[/h3]
[list]
[*] [b]Building[/b]: machine and catgirl styles sit in the build menu's Furniture category; only terminal admins (on an admin role list and with the native add-item permission) can see, build and remove them.
[*] [b]Registering[/b]: once placed, right-click "Register as economy terminal (ATM, no radio)" or "Register as economy terminal (trade station, with market radio)"; both trade the same, only the radio differs.
[*] [b]Switching[/b]: "Remove terminal registration" first, then register again; no need to rebuild.
[*] [b]Vanilla cabinets[/b]: once registered, players cannot remove, move or dismantle them; for protection from fire as well, use a custom terminal.
[/list]
[h3]Market radio[/h3]
[list]
[*] [b]Market summaries[/b]: trade stations broadcast them on a timer, ATMs never do; interval 0 stops only the summary.
[*] [b]Voice pickup[/b]: "Trade station voice pickup" under Settings - Market radio is [b]off by default[/b].
[*] [b]Once on[/b]: it still needs server voice chat enabled and follows each player's push-to-talk or voice activation; nearby and lower-floor devices may hear it, so it is not private chat.
[*] [b]Not fully tested yet[/b]: general chat relay and the various distance cases.
[/list]
=== ⚙️ Permissions
Three separate role lists, picked from the server's native roles, custom roles included:
[table]
[tr][th]List[/th][th]Default[/th][/tr]
[tr][td]Write access[/td][td]admin[/td][/tr]
[tr][td]Read-only[/td][td]moderator[/td][/tr]
[tr][td]Debit own account[/td][td]none[/td][/tr]
[/table]
[list]
[*] [b]Adjustments[/b]: need a reason and respect version checks and limits (per transaction, per admin per day, server-wide per day), each one audited.
[*] [b]Role management needed[/b]: changing the role lists, admin limits and seasons also needs native role-management permission; economy write access alone is not enough.
[*] [b]Your account[/b]: with economy write access, look up your login on the Players tab and enter a positive amount and a reason. The audit log includes the transaction ID. Debits also require a role on the list for debiting your own account. You cannot freeze or unfreeze your own account.
[*] [b]Non-English role names[/b]: if a role name has non-English characters (Chinese, accented letters, etc.), pick it in the economy admin panel; typed into the sandbox fields, those characters get corrupted on every server restart and the role silently loses its economy permissions.
[/list]
=== Logins and existing servers
[list]
[*] The primary player uses their exact, case-sensitive server login, even after a change of Steam account. Hosts must control login access and name reuse. The mod cannot reliably distinguish recreated names, every respawn, or hosted games. Split-screen seats 2–4 are excluded.
[*] Check-ins keep their existing settings, server caps and counters. Separate logins count separately, including previously restricted ones. Earlier merges still share a wallet, mail and check-ins even when online together. Leases stay with their original login.
[*] Stop the server and back up all data before upgrading. Under Admin > Legacy logins (called Identity in older screenshots), writes need permission, a reason and confirmation and are audited. Disabling sharing does not split assets or open a new wallet. Releasing a reserved name gives its next user access to existing assets. Verify ownership first. Freezing is separate.
[/list]
=== ⚙️ Seasons and integration plans
[h3]Seasons[/h3]
[list]
[*] [b]View[/b]: Admin - Seasons shows current and past seasons.
[*] [b]Set up[/b]: with native role-management permission, set the season length (real days, 0 = manual) or start the next season with a reason.
[*] [b]New season[/b]: the old season's results are archived; balances and characters are kept.
[/list]
[h3]Integration plans[/h3]
[list]
[*] [b]Who sets prices[/b]: each mod sets the price, currency, limits and rental period of its own paid slots (Vehicle Manager: its settings file and in-game settings window).
[*] [b]Plans[/b]: read-only; shows each product's current terms, where they were last changed, any settings file error, and how many auto-renewals wait for players to agree to changed terms.
[*] [b]Accounts & refunds[/b]: lists every player's slot orders, newest first; click an order to see only that player.
[*] [b]Refunds[/b]: an order that can be refunded has its own Refund... button, and the confirmation says how much goes back to whom and what happens to the slots or rental.
[/list]
[h3]Removing a mod that provides slots[/h3]
[list]
[*] [b]Freeze when absent[/b]: a mod can register its slots this way. If such a product has not shown up about 1 minute after the server starts, its rentals stop where they are: no expiry, no rent charged, no reminders, and auto-renew consent is kept.
[*] [b]Where you see it[/b]: Accounts & refunds shows those rentals as frozen with the time left, and the Audit page records the freeze and the resume.
[*] [b]Mod back[/b]: each rental continues from the time it had left.
[*] [b]Mods that did not choose this[/b]: their rentals keep their original end time while the mod is gone, they are just not charged.
[*] [b]Crash rollback[/b]: freeze time since the last save can be undercounted.
[/list]
=== ⚙️ World saves and companion
[h3]World saves[/h3]
[list]
[*] [b]Transfers settle on the world save[/b]: selling to the shop, listings, auctions, deliveries and paying with items on a buy order all wait for a world save. Player saves do not replace it.
[*] [b]Two ways to confirm[/b]: with companion, it confirms. Without it, the mod checks when the world save file was last written every 15 seconds; one complete world save confirms the transfers finished before the previous check. No restart, and players do not need to log in again.
[*] [b]Limit[/b]: each player can have up to 64 unconfirmed item transfers; confirmed ones free up the room.
[*] [b]Item transfers only[/b]: paid slots of other mods (except ones that work as soon as you pay), mailbox delivery confirmation and taking back old copies after a crash still need companion or a server restart.
[/list]
[h3]World save assist[/h3]
[list]
[*] [b]What it does[/b]: sandbox option "World save assist (minutes)", default 10, 0 = never step in. While the server option SaveWorldEveryMinutes is 0, the mod asks the server to save the [b]whole world[/b] once in any of these cases: a player's item transfers not yet confirmed by a save reach 32 (half the limit of 64), a transfer has to wait for a save before it can go on, or the server's transfer receipts are nearly full. It sets SaveWorldEveryMinutes to this value for the current run and puts it back to 0 once it sees the save. Two such saves are at least that many minutes apart; if that save could not confirm those transfers yet, the mod asks again after that many minutes.
[*] [b]Active as soon as you update[/b]: existing servers need no setup. Without one of the cases above the mod never asks for a save; set this option to 0 if you do not want it.
[*] [b]Engines that already save are left alone[/b]: with SaveWorldEveryMinutes above 0 the server keeps saving at its own interval. A server saving with a scheduled save command is asked only in the cases above, when no save was seen for that many minutes.
[*] [b]Hands off once someone else changes it[/b]: while the value is set, turning the option to 0 puts the original value back and another number of minutes is followed; if someone sets it back to 0 or to another value, the admin panel only shows it and the mod leaves it alone until the option is turned off and on. The admin command reloadoptions puts server options back to the settings file's values, which counts as set back.
[*] [b]If the save never shows[/b]: once the value is set the server saves as soon as it can (a running backup delays it) and the mod puts the value back when it sees that save, usually in under 20 seconds; on a new world that has never been saved, the first request waits for one more save at that interval. When no world save is seen, the value stays and the server saves at that interval until one is seen. While the value is set, any change of a server option writes it into the server settings file; from the next start the server then saves on its own timer and the mod will not set it back to 0. To undo that, set SaveWorldEveryMinutes back to 0 in the settings file yourself.
[*] [b]Saves pause the server[/b]: a world save stalls the server briefly; past about 0.6 s every player sees a short pause screen. When Longest stall around saves (estimate) in the admin panel reaches 600 ms: if the mod asked for that save, raise the minutes or set 0 and schedule saves yourself; otherwise check the server's own save schedule or other stalls.
[*] [b]Where to look[/b]: System > Saves and storage in Economy Administration shows who confirms saves and why, world saves this run and the last one, the longest stall around saves, the assist state, SaveWorldEveryMinutes, and transfer receipts against their limit.
[/list]
[h3]Limits without companion[/h3]
[list]
[*] [b]File time only[/b]: confirmation only checks when the world save file was written, not its content. While the server runs, do not overwrite or restore the world save from outside, do not run two server processes on the same save folder (once detected, confirmation stays off until restart), keep the save on a local disk, and shut down with quit.
[*] [b]Worst case[/b]: after one of those and then a crash, items transferred in that time may need an admin to give them back from the recovery records.
[*] [b]Used companion before[/b]: while its confirmation file (durable.json in the economy folder; see System - Root folder) is still there but has not been accepted this run, the world save time takes over only after 2 world saves and 10 minutes; on a server that no longer uses companion, delete that file to skip the wait. Once it takes over, the admin overview warns that the companion file is not being updated, because mail delivery confirmations and other mods' paid allowances still wait for it.
[/list]
[h3]companion[/h3]
[list]
[*] [b]What it is[/b]: a Node 24 tool shipped with the source; it [b]does not run with a Workshop subscription[/b]. Deploy it on the server host.
[*] [b]Save confirmation[/b]: it reads the content of the world save, which is more reliable than the file time; once it has confirmed this run, the file time is normally not used. Paid slots also need it (or a restart) to start.
[*] [b]Stopped mid-run[/b]: if it stops after it has confirmed this run, the world save time takes over for item transfers once companion has not caught up with a world save for 10 minutes and through the next world save, and the admin overview warns that the companion file is not being updated. It switches back when companion catches up. If you no longer use companion, you can delete the confirmation file: the warning goes away, but the wait above is not shortened. While the world save time stands in, the file-time limits above apply too.
[*] [b]Update together[/b]: if you run it, update it whenever you update this mod.
[/list]
[h3]Deploying[/h3]
[olist]
[*] Put the companion folder from the GitHub source on the server host and install Node.js 24 or later.
[*] Copy .env.example to .env and set:
[list]
[*] ZOMBOID_DIR: the same data folder as the game server (empty = current user's Zomboid folder)
[*] SERVER_NAME: must match the server name
[*] ECONOMY_DIR: empty = mod_storage/minidoracateconomyfor42/MinidoracatEconomy; if set, only that full path
[*] COMPANION_STATE_DIR: required. companion's own private folder, separate from ZOMBOID_DIR, for example EconomyState next to it; not inside mod_storage, Lua/MinidoracatEconomy, Saves or db. Keep its old contents when you upgrade
[*] REPORT_OUTPUT_DIR: reports; open a new one for 42.23 and keep old pending reports
[/list]
[*] In the companion folder run npm install, then keep npm start running.
[*] Check save confirmation under System in Admin.
[/olist]
[h3]Daily report[/h3]
[list]
[*] [b]npm run report[/b]: writes the previous day's cash-flow report (npm run report -- --date 2026-09-13 for a given date); run it by hand or from a host scheduler.
[*] [b]Read-only[/b]: it calls no AI and changes no accounts.
[*] [b]Access[/b]: the report contains player accounts and admin reasons, so restrict access to the file.
[/list]
=== ⚙️ Moving to 42.23 and "Economy is off"
[h3]Upgrading from 42.22[/h3]
[list]
[*] [b]Most owners do nothing[/b]: this mod needs Build 42.23.0. On the first start after the update the server copies the economy files from the old folder, Zomboid/Lua/MinidoracatEconomy, to the new one, Zomboid/mod_storage/minidoracateconomyfor42/MinidoracatEconomy, checks them and only then turns the economy on.
[*] [b]The old folder is never changed or deleted[/b]: leave it there if you can, and do not delete single files in it. Accounts this world no longer remembers are not copied, and their old statements are only found while the old folder is there. If you must clear the folder, stop the server, move all of it to a backup and keep that backup.
[*] [b]That start takes a little longer[/b]: about 10 seconds for 1,812 files (47 MB) and 33 seconds for 30,000 small files (66 MB) on our test machine, more on a slow disk. If it is cut short, the next start does it again by itself.
[*] [b]Back up first[/b]: stop the server and back up the world save together with the old folder. From then on, back up and restore the world save together with the new folder.
[*] [b]Stay under 24 hours of downtime[/b]: after more than that, all running auctions are cancelled: the items go back to the seller and the bids are refunded.
[*] [b]Already ran 42.23 with an older version of this mod[/b]: each folder holds part of the history. The same start joins them and turns the economy on. Until the console prints migration done, do not go back to an older version and leave both folders alone. If it is cut short, the next start finishes it.
[*] [b]companion[/b]: before adding it later, stop the server and move the old folder to a backup; it does not start while that folder exists.
[/list]
[h3]Players see "Economy is off"[/h3]
The window says why, and the server console prints Economy is OFF with the next step. No economy records are written while it is off. Restart the server after fixing it.
[list]
[*] [b]Pause marker[/b]: when the files are ready, delete MinidoracatEconomy.switch from the Zomboid folder.
[*] [b]Old records of another world[/b]: a new world does not take over an old world's records. Stop the server and move both the old and the new folder to a backup; skip one that is not there. To keep your shop catalog, whitelist, the daily issue caps of other mods or icons, copy catalog.json, whitelist.json, source-caps.json and icons from that backup to the new folder.
[*] [b]Folder and world do not match[/b]: stop the server and restore the world save and the economy folder from backups taken at the same time. If you went back to 42.22 for a while and are upgrading again, move the new folder to a backup instead; the copy is made again.
[*] [b]Half copied or joined, old folder gone[/b]: put the old folder back; the next start finishes the job.
[*] [b]Copying, reading or writing failed[/b]: look for the file named in the console, then check disk space and folder permissions.
[/list]
[h3]Both folders hold files[/h3]
A server that never used companion joins them by itself. The economy only stays off when the mod cannot be sure the two parts fit: the console gives the reason after migration stopped, neither folder was changed, and you should [b]delete neither[/b]. To merge by hand, use the companion folder from the GitHub source (Node.js 24 or later):
[olist]
[*] Block automatic restarts, stop outside deposits, the server and companion, and create an empty file MinidoracatEconomy.switch in the Zomboid folder.
[*] Back up the world save, both folders and the companion state folder if you have one.
[*] In the companion folder run npm install, set ZOMBOID_DIR to the Zomboid folder, then run npm run merge-roots -- --out OUT. OUT is a folder that does not exist yet, outside Lua and mod_storage. If you ran companion, add --state and its state folder.
[*] On exit code 0, move both folders to a backup and move OUT/MinidoracatEconomy to the new folder's place. On any other code move nothing and read the message or the report.
[*] Delete MinidoracatEconomy.switch and start the server.
[/olist]
[h3]Servers that used companion: move by hand[/h3]
With companion files in the old folder nothing is copied automatically, so that no deposit order is missed.
[olist]
[*] Block automatic restarts, stop outside deposits, the server and companion, and create an empty file MinidoracatEconomy.switch in the Zomboid folder.
[*] Back up the world save, the old folder and the companion state folder.
[*] Move the companion state folder (checkpoint, orders.json) out of the economy folder, keep its content, and point COMPANION_STATE_DIR in the companion settings to it.
[*] Make sure the new folder does not exist, then move the whole old folder to its place.
[*] Update companion and leave ECONOMY_DIR empty.
[*] Delete MinidoracatEconomy.switch, start both, and check System in Admin.
[/olist]
=== ⚙️ External point deposits
[list]
[*] [b]Not subscribe-and-go[/b]: the game and companion provide the interface and order flow, but you need your own external points system, linking to Steam accounts, and your own bridge deployed.
[*] [b]Not only Discord[/b]: other points services (a group bot or a website, for example) can deposit too and carry their own name; deposit notices, wallet history, statements and the admin cash flow all show that name. See docs/deposit-orders-api.md on GitHub for how to connect.
[*] [b]Shared settings[/b]: deposit rate, per-order range and daily caps are set per currency and shared by every source. The System page lists how much each source has deposited.
[*] [b]Not needed for trading[/b]: basic in-game trading needs no Discord or other outside service.
[/list]
=== ⚙️ Asset reconciliation
[list]
[*] [b]Pending, not guessed[/b]: with incomplete source or save evidence the system keeps a pending entry rather than reissuing or deleting.
[*] [b]Server-wide overview[/b]: Admin - Reconciliation can recheck the whole server and resolve one by one or in batches (Ctrl/Shift); each needs a reason and is re-verified. Read-only roles can only view.
[*] [b]Skateboards with replacement parts[/b]: if a rollback undoes both a trade and a claim, the server takes back only the board and original parts it can verify. Players keep their own replacement parts in their inventory. If an older board lacks delivery records or parts cannot be removed safely, the board stays intact pending review in Reconciliation. Include the server’s Economy data folder in your backups.
[*] [b]Never clear by hand[/b]: check companion, world saves and the save confirmation status on the System page first.
[*] [b]Vouch for source[/b]: when a mailbox item's claim is too old for the server to judge, listing it is refused and a record appears here. Once you have confirmed the purchase or return was real, Vouch for source lets the item trade. It only marks the source as confirmed and creates no item or money; it is unavailable while the listing, auction or buy order it came from still holds it.
[/list]
[h3]Crash duplicates[/h3]
[list]
[*] [b]How it happens[/b]: when the world save is newer than a player save, the older save can bring back items already listed, auctioned or sold to the system, possibly already passed to someone else.
[*] [b]Taken back[/b]: for the very item the same account transferred, once the trade is in a world save the copy is taken back at the holder's login with a notice and a SYSTEM line in Audit.
[*] [b]Every other case is the owner's choice[/b]: when the copy is in another account's hands, or the server cannot confirm it is the very item that was transferred, the sandbox option "Old copies the server cannot verify" decides: leave as ordinary item (default, nothing removed), hold for administrators (nothing removed; it goes on the Reconciliation list, where an admin can press Remove on that record), or take back automatically. Items taken back by the last two keep a snapshot.
[*] [b]Left pending[/b]: worn, hotbar and non-empty bag items, two pieces with the same ID, or copies the server's records cannot place.
[/list]
[h3]Restore[/h3]
[list]
[*] [b]How[/b]: select that Audit line, press Restore and give a reason; a copy rebuilt as it was when reclaimed is mailed to the holder. When Restore is unavailable on a line, that reclaim kept no snapshot (the very item an account claimed from the mailbox and then transferred itself).
[*] [b]Limits[/b]: once per reclaim; only the latest 200 are kept.
[*] [b]Only real mistakes[/b]: the original still exists in the world, so [b]restore only real mistakes[/b], or there will be one extra.
[/list]
[h3]Crashes and buy orders[/h3]
[list]
[*] [b]Not rebuilt from player saves[/b]: items held in an order or in transit are mailed back to their owners, and money follows the world save.
[*] [b]Discard only[/b]: for held buy-order records, Reconciliation can only discard, not restore (same as system buyback).
[*] [b]Mailed back by itself[/b]: anything the system can prove.
[/list]
=== ⚠️ Known limits
[list]
[*] [b]Dedicated multiplayer servers only[/b]: single-player and Host / co-op are not supported.
[*] [b]Not every modded item can be traded[/b]: skipping review only lifts the category restriction on eligible items. Item type and state checks still apply.
[*] [b]Protection has limits[/b]: see "Protection" under "Economy terminals".
[*] [b]Radio voice[/b]: not private chat, see "Market radio" under "Terminal and market radio settings".
[*] [b]Letters after a crash[/b]: in rare cases, what is handed over again after a server crash may not be right; please have an admin make up for it by hand.
[*] [b]No backup feature[/b]: apart from World save assist, this mod never changes server settings or forces extra saves; for what to back up, see the FAQ "Server owners: is there a backup feature?".
[*] [b]Can't be removed from a world that has used it[/b]: every player would be unable to load the world; this is vanilla B42 behavior, see the FAQ "Server owners: can I remove this mod from a world that has used it?".
[/list]
=== ❓ FAQ
[h3]Why are the buttons greyed out, browse only?[/h3]
[list]
[*] To trade, stand within 2 tiles of a registered terminal, on the same floor. Map ATMs count too by default; the server owner can turn that off.
[*] If the top of the Economy Center shows Guide me, press it and follow the golden arrow. If not, ask an admin where the terminal is.
[/list]
[h3]Why can't I list my item?[/h3]
[list]
[*] [b]Not every modded item can be traded[/b]. If only its category is closed and requests are enabled, request that item type at a terminal or support an existing request.
[*] Live animals and annotated maps (stash maps) can never be listed, whatever the whitelist; neither can rotten food, favorite or broken items, equipped items (except heavy ones carried in both hands, such as generators), bags or key rings with something inside, written or locked notes and paper, poisonous or poisoned food, fertilized eggs, containers with more than one fluid, or devices holding a disc or tape.
[*] The listing picker's verdict is what counts; it explains why and what to do.
[/list]
[h3]Why won't the shop buy my item?[/h3]
[list]
[*] It only buys items as good as new: full condition, unused, never repaired, clothing without holes or dirt. The name must be the original one, or the delivery name set for that entry. For food, see "Selling back" under "System shop".
[*] Radios and walkie-talkies: tuned and saved channels don't matter. A different charge, battery, on/off state, volume or headphones is refused, and so is a hand-built one whose values differ from the vanilla defaults.
[*] The sell window lists how many it won't take and why.
[/list]
[h3]Can I list clothing, watches, bags, keys or furniture?[/h3]
[list]
[*] Yes. By default, the whitelist must allow the item type or its category. Watches are Accessories. The categories for bags, keys, furniture and pocket watches are closed by default.
[*] Holes, patches, blood, dirt, wetness, colour, alarm settings, key IDs, a padlock's key count, a lamp's bulb and colour, a radio's saved channels and a hand-built radio's stats reach the buyer as they are; empty bags and key rings first.
[*] Take clothing off first: the picker marks "Wearing" and "In hand". A patch sewn over a hole cannot be kept: remove it, or at Tailoring 8+ remove it and repair the hole with the same fabric.
[/list]
[h3]Does food spoil while listed?[/h3]
[list]
[*] Yes. Perishable food keeps spoiling while held by the market.
[*] Home-canned jars keep their shelf life, and added spices and food-sickness relief go with the food.
[*] Dishes made with added ingredients can be listed too; the market shows their ingredients.
[/list]
[h3]It says "Identity not verified"?[/h3]
[list]
[*] Use the primary player and check your exact login spelling and case.
[*] If it really is your account, give an admin your Player ID.
[/list]
[h3]The system took an item out of my bag?[/h3]
[list]
[*] After a server crash an older save can bring back items already listed, auctioned or sold. Once the server confirms it is the very item the same account transferred, and the trade is in a world save, the copy is taken back at login with a notice and a line in My market history.
[*] If that item is in another account's hands, the server owner's setting decides; by default it is left alone.
[*] Worn, hotbar and non-empty bag items, and copies the records can't settle, are left alone for now.
[*] If it looks wrong, give an admin your Player ID; they can restore it if a restore record was kept when it was taken.
[/list]
[h3]I can't hear the market radio?[/h3]
[list]
[*] Check the device is on, volume is not 0, the band fits and you are in range.
[*] After picking "Market Radio" press tune to switch over.
[*] When the server changes the frequency the preset list updates, but the channel you are tuned to doesn't switch by itself.
[/list]
[h3]Can I use radio voice as private chat?[/h3]
[list]
[*] No, nearby and lower-floor devices may hear it. See "Market radio" under "Terminal and market radio settings".
[/list]
[h3]Why can't I find older records?[/h3]
[list]
[*] Search covers loaded records only: the latest 20 statement entries, up to 200 per month lookup, and up to 200 market history records.
[*] The interface shows the range and never treats unloaded data as "no results".
[/list]
[h3]My trade was refused: source could not be confirmed?[/h3]
[list]
[*] The message lists the affected items and the next step, shown separately: something you can do (such as claiming first), a world save to wait for, or an admin check.
[*] If an admin is needed, give them the Player ID at the bottom of the navigation rail.
[*] For an item claimed from the mailbox long ago, the refusal leaves a record in Reconciliation, where an admin can vouch for its source.
[/list]
[h3]I paid for a slot but it is not active yet?[/h3]
[list]
[*] Vehicle Manager slots work as soon as you pay.
[*] Other mods may wait for a save: the payment shows as accepted, waiting for save confirmation, or unknown, and the rental starts once the payment is confirmed as saved.
[*] A timeout only re-checks the original order, never charges again.
[/list]
[h3]Server owners: players say the Economy Center won't open?[/h3]
[list]
[*] It says "Economy is off": see "Moving to 42.23".
[*] Make sure UI Library is up to date (API rev 11 or later).
[*] Server and clients must be on the same version and fully restarted.
[/list]
[h3]Server owners: players see "These items cannot be transferred" and items cannot move?[/h3]
[list]
[*] Usually the world was not saved yet. If the server never saves on a timer, turn on World save assist (sandbox) or set SaveWorldEveryMinutes; no restart needed.
[*] Details: Saves and storage on the System page.
[/list]
[h3]Server owners: a player sees "Identity not verified"?[/h3]
[list]
[*] Check Legacy logins for reservations and disabled or shared names. If records are unclear, stop the server and check backups. Never clear the old files.
[/list]
[h3]Server owners: a new shop item still can't be listed?[/h3]
[list]
[*] Shop catalog and Listing whitelist are separate lists; allow it on the Listing whitelist page as well.
[*] For the categories closed by default and the items that can never be listed, see "Listing whitelist"; the player's picker names each item's category and why it is refused.
[/list]
[h3]Server owners: is there a backup feature?[/h3]
[list]
[*] No. Stop the server and use your host's tools to back up, at the same point in time: the world save, the server whitelist database (db folder), the whole economy data folder (Root folder on the System page) and, if you run companion, its private state. Restore them together too.
[/list]
[h3]Server owners: can I remove this mod from a world that has used it?[/h3]
[list]
[*] [b]No[/b]: once the server has run a world with this mod, taking it out still lets the server start, but every player gets an error when joining and can't load the world.
[*] [b]This is vanilla B42 behavior[/b]: the world save remembers the names of this mod's two terminals. Without the mod, players' games can't find them. This mod can't clear that record.
[*] [b]Building one doesn't matter[/b]: it happens even if no terminal was ever built; demolishing or unregistering terminals doesn't help either.
[*] [b]What the error looks like[/b]: the player's console.txt has Missing dictionary script on client: Base.MinidoracatEconomyTerminal (or Base.MinidoracatEconomyCatTerminal).
[*] [b]To recover[/b]: put the mod back on the server (in both Mods= and WorkshopItems=) and players can join again; to remove it for good, start a new world.
[*] [b]Don't delete the save's WorldDictionary file[/b]: items in the save are stored by its ID numbers, so every item in the world would stop matching.
[/list]
=== 💬 Feedback
[list]
[*] [b][url=https://github.com/Minidoracat/MinidoracatEconomyFor42/issues]GitHub Issues[/url][/b]:
[list]
[*] Players: say which page, what you did and what message you saw; screenshots help.
[*] Server owners: include the mod version, steps to reproduce and the server log lines containing MinidoracatEconomyFor42.
[/list]
[*] [b][url=https://discord.gg/Gur2V67]Discord community[/url][/b]
[/list]
