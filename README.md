<img src="logo.png" width="128" alt="Forever Item Tracker PLUS logo">

# Forever Item Tracker PLUS

A minimalist WoW Forever addon that does eight things:

1. **Alt inventory on tooltips.** Hover any item to see how many each of your characters has, with an icon for where it is: bags, bank, mail or equipped. Hover your gold (the backpack button, or the coins at the bottom of your bags) to see every character's gold and a total. The game's vendor sell price is moved down next to the AH price, so the prices sit together. The Vendor and AH prices are for one item ("each"), even when you hover a stack.
2. **Auction house prices on tooltips.** Click the **Full Scan** button under the auction house window to scan prices; a progress bar shows above the window, and the auction house is covered until the scan finishes (searching, buying and posting don't work during a scan). The button counts down when the server needs you to wait (one full scan per 15 minutes). If the auction house is busy when you click it, it waits a few seconds and then scans. If the server doesn't respond to a scan within 30 seconds, the scan stops and you can click Full Scan again right away. There are no automatic scans. Tradeable items then show the lowest buyout per unit from the last scan and how long ago it ran. The age turns red after 12 hours.
3. **Bank restocking.** At the bank, the **Deposit** button (bag → bank, below the bank window) moves every item in your bags that the bank already has into the bank, and **Withdraw** (bank → bag) moves every item in your bank that your bags already have into your bags. To move just one item, Ctrl+click it: every stack of it goes to the other side. Talking to a banker opens your bank straight away, without the dialogue (hold Shift to see the dialogue). Under the buttons, **Net worth** shows your gold plus what your unbound items in bags, bank and mail would fetch at their last AH scan price; hover it for the breakdown and a total for all your characters.
4. **Sell all of an item.** At a vendor, Ctrl+right-click an item in your bags to sell every stack of it you're carrying. The vendor's Sell All Junk button sells right away, without asking you to confirm. The total it sold for is printed in chat. The coin button on your bags sorts them by value: the most valuable stacks first (count times the higher of the AH and vendor price).
5. **Crafting cost and profit.** In your professions window, each recipe in the list shows what its reagents cost at the last auction house scan's prices (a grey +? means a reagent had no price). The selected recipe shows its profit after the AH's 5% cut, with the scan's age beside it; hover it for a breakdown per reagent. Reagents you can make yourself are priced by what their own reagents cost (a transmute only counts when you need just one, because of its cooldown). Click **Unlearned** (at the top of the professions window, next to its close button) to open a window beside it listing the recipes you haven't learned, each with where it comes from in a word or two (it closes with the professions window); hover one to see where it comes from: trainer, vendor (name, zone and map coordinates), quest (name and zone), container or drop (creature and zone), and the recipe item with its AH price.
6. **Disenchant value.** Armor and weapons of uncommon quality and up show their average disenchant value under the AH price: the Classic disenchant chances for their item level, quality and type, with each material at its last AH scan price. Soulbound gear shows it too.
7. **Waylaid Crates.** A crate's tooltip shows its cheapest fill at the last AH scan's prices (for example 20 x Peacebloom), or the crafting cost if you can make a fill item for less. Under it is the Cost per Merchant's Favor the crate rewards: the crate's AH price plus the fill, divided by its favor.
   **Craftsman's Writs** work the same way: the tooltip shows the item the writ asks for, its AH price, and what it costs to make yourself if you know the recipe.
   **Recipes** (patterns, plans, manuals and so on) show the cost to craft what they teach: a total at the last AH scan's prices, then one line per reagent (for example 2 x Silk Cloth). A reagent you can make yourself counts at whichever is cheaper. Recipes you hover at a trainer show the same.
8. **Ledger.** Every money transaction on every character. Click the coin button on the minimap (drag it to move it) to open it. It opens on the character you're playing and today, with one row per source (loot, quests, vendors, repairs, auction house, mail, trades, training, flights, guild bank, talent respecs, other NPC services) showing how many transactions and how much was earned, spent and net. Click a source to see its transactions like a spreadsheet: date, character, details (the item sold or bought, the quest, who the mail or trade was from, where you flew) and amount; click a column to sort, scroll to page through, and **< All sources** to go back. Pick another time range (yesterday, last 7 or 30 days, all time) from the dropdown, use the arrows to show another character or all of them, and **Copy as CSV** to paste what's shown into a real spreadsheet. Type in the search box at the bottom right (for example "arcanite bar", a player or a place) to list every transaction whose details mention it, across all sources and all time; pick a range or character to narrow it, and clear the box to go back. The bottom line totals what's shown; hover it for earned and spent by source. Gold spent that doesn't fit a source shows as Other spending, never as loot. Looted gold, including your share when others loot, is one row per character per day (for example "looted 37 times"). It keeps the last 10,000 transactions.

   **Price history.** Click **Price history** at the top of the ledger. Drag an item into the slot, Alt+click one in your bags, the auction house or a chat link, or search for any item a scan has priced. The graph shows its lowest buyout per unit over the last 7, 30 or 90 days, with the low, high, average and change underneath. Searching the auction house updates the price of anything it shows, and adds a point to its history, too. Every Full Scan adds a point to the graph, however many you do a day (prices are saved only when they change, to keep the saved data small), and 90 days are kept. Hover the graph for the price at each scan. Item tooltips also show a small graph of the last 7 days, once an item has prices from more than one scan.

## Install

1. Download the latest `ForeverItemTrackerPlus-*.zip` from [Releases](https://github.com/ashishkhatri/foreverledger/releases).
2. Unzip it into `World of Warcraft\_forever_\Interface\AddOns\`, so you end up with `AddOns\ForeverItemTrackerPlus\ForeverItemTrackerPlus.toc`.
3. Restart the game (not just `/reload`) the first time, so the icons load.

Log into each character once, and open the bank and mailbox on it, so its items are recorded.

## Commands

Use `/fitp` or `/itemtracker`.

| Command | What it does |
| --- | --- |
| `/fitp ledger` | Open the ledger (same as the minimap button) |
| `/fitp scan` | Scan the auction house now (it must be open) |
| `/fitp gold` | Print every character's gold to chat |
| `/fitp deposit` | Move every bag item the bank already has into the bank (same as the Deposit button) |
| `/fitp withdraw` | Move every bank item your bags already have into your bags (same as the Withdraw button) |
| `/fitp bags` | List the bag containers being scanned |
| `/fitp forget Name[-Realm]` | Remove a character |

## Notes

- A full auction house scan can freeze the game for a few seconds on busy realms.
- Prices are stored per realm and faction, so a scan at a neutral auction house replaces your faction's prices.
- Items you mail to one of your own characters count in that character's mailbox as soon as the mail is sent. Items you buy on the auction house count in your mailbox as soon as the purchase goes through. Other mail shows once that character opens the mailbox.

## Releasing

Change the `## Version:` line in `ForeverItemTrackerPlus.toc` (for example to `1.2.0`) and push to `main`. The Release workflow tags that version, builds `ForeverItemTrackerPlus-v1.2.0.zip` and publishes it as a GitHub Release. If the `CF_API_KEY` repository secret is set, it also uploads the zip to [CurseForge](https://www.curseforge.com/) (project ID from `## X-Curse-Project-ID:` in the `.toc`), tagged with the newest WoW Forever game version. A version that's already been released is skipped. You can also run the workflow by hand from the Actions tab.

## License

MIT

## Credits

Where recipes come from is WoW Forever's own data from [AllTheThings](https://github.com/ATTWoWAddon/AllTheThings) (MIT License, see `LICENSE-AllTheThings`): vendors, quests, drops, places and quest names. Trainers, and which item teaches which recipe, come from [LibProfessionDB](https://www.curseforge.com/wow/addons/libprofessiondb) by Pimptasty, its WoW Forever set (MIT License, see `LICENSE-LibProfessionDB`). Drop chances come from the [CMaNGOS Classic](https://github.com/cmangos/classic-db) loot tables, for recipes that drop there too.
