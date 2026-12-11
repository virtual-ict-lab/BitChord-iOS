package com.music.bitchord.data.settings

class Setting<T>(var value: T)
object AppSettings {
    val discordSwapTitle = Setting(false)
    val discordActivityName = Setting("")
    val discordActivityType = Setting("listening")
    val discordStatus = Setting("online")
    val discordUseDetails = Setting(false)
    val discordButton1Visible = Setting(true)
    val discordButton2Visible = Setting(true)
    val discordButton1Text = Setting("")
    val discordButton2Text = Setting("")
}
