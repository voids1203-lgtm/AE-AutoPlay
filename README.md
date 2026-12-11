# Anime Expedition — Auto Play

Menu (WindUI) for the Roblox game Anime Expedition: Auto Play, Story, Task Farm (Halloween / Expedition / Rift), Challenges, Summon, Discord webhook.

## Install

Put this line in your executor's **autoexec** folder (the game rejoins between lobby and matches, so the menu must start by itself each time):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/voids1203-lgtm/AE-AutoPlay/main/AnimeExpedition_AutoPlay.luau"))()
```

Your teams and Auto Play presets are read from your own account: pick them in the menu (Tasks tab → "Refresh teams & presets" if a list is empty). Settings are saved in your executor's `workspace` folder (`AE_AutoPlay_*.json`).
