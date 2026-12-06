package dev.magina.gateway

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/** 首次解锁后的开机广播恢复网关服务（不启动界面）。 */
class GatewayBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED || !GatewayService.resumeAfterBoot(context)) return
        try {
            context.startForegroundService(Intent(context, GatewayService::class.java))
        } catch (e: IllegalStateException) {
            Log.w("GatewayBoot", "系统未允许开机恢复网关，不重试", e)
        } catch (e: SecurityException) {
            Log.w("GatewayBoot", "开机恢复网关缺少系统许可，不重试", e)
        }
    }
}
