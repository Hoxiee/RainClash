package com.rainclash

import android.app.Application
import android.content.Context
import com.rainclash.common.GlobalState
import com.rainclash.core.CoreBridge

class RainClashApplication : Application() {
    override fun attachBaseContext(base: Context?) {
        super.attachBaseContext(base)
        GlobalState.init(this)
    }

    override fun onCreate() {
        super.onCreate()
        CoreBridge.attach(this)
    }
}
