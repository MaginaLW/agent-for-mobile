package dev.magina.gateway

import android.content.Context
import android.provider.Settings
import android.view.inputmethod.InputMethodManager
import dev.magina.gateway.a11y.GatewayA11yService
import dev.magina.gateway.core.Audit
import dev.magina.gateway.core.InputCommitEvidenceStore
import dev.magina.gateway.core.PreparedTargetEvidenceStore
import dev.magina.gateway.core.RetryGuard
import dev.magina.gateway.core.SkillPack
import dev.magina.gateway.core.TokenStore
import dev.magina.gateway.core.UiMutationCoordinator
import dev.magina.gateway.ime.ImeBridge
import dev.magina.gateway.macro.MacroCatalog
import dev.magina.gateway.notification.GatewayNotificationListenerService
import dev.magina.gateway.testing.TestControl
import dev.magina.gateway.testing.TestControlProvider

/** L0 全局装配：技能包、宏目录、审计、重试守卫、能力位、token/端口。 */
object Gateway {
    const val DEFAULT_PORT = 8848

    lateinit var appContext: Context; private set
    lateinit var skills: SkillPack; private set
    lateinit var macros: MacroCatalog; private set
    lateinit var audit: Audit; private set
    lateinit var testControl: TestControl; private set

    val retryGuard = RetryGuard()
    internal val monotonicClock: () -> Long = { System.nanoTime() / 1_000_000L }
    val inputCommitEvidence = InputCommitEvidenceStore(clock = monotonicClock)
    val preparedTargetEvidence = PreparedTargetEvidenceStore(clock = monotonicClock)
    val uiMutationCoordinator = UiMutationCoordinator()

    fun init(context: Context) {
        if (::appContext.isInitialized) return
        appContext = context.applicationContext
        skills = SkillPack(appContext)
        macros = MacroCatalog(appContext, skills::isBlockedApp, skills.appAliases)
        audit = Audit(appContext)
        testControl = TestControlProvider.create(appContext)
    }

    private val tokenStore: TokenStore by lazy {
        val prefs = appContext.getSharedPreferences("gateway", Context.MODE_PRIVATE)
        TokenStore(
            read = { prefs.getString("token", null) },
            write = { prefs.edit().putString("token", it).commit() },
        )
    }

    fun token(): String = tokenStore.current()

    fun caps(): List<String> = buildList {
        if (GatewayA11yService.instance != null) add("a11y")
        if (imeEnabled()) add("ime")
        if (ImeBridge.active) add("ime_active")
        if (Settings.canDrawOverlays(appContext)) add("overlay")
        add("ocr")
        if (GatewayNotificationListenerService.isConnectedAndGranted(appContext)) add("notif")
    }

    fun imeEnabled(): Boolean {
        val imm = appContext.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
        return imm.enabledInputMethodList.any { it.packageName == appContext.packageName }
    }
}
