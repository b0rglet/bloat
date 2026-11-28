package dev.slopbot.bloat

import android.app.Application
import dev.slopbot.bloat.push.FlavourTransport

class BloatApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        // A push can start the process without an activity or Flutter engine.
        FlavourTransport.initialize(this)
    }
}
