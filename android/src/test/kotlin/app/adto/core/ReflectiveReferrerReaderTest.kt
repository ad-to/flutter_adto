package app.adto.core

import android.content.ComponentName
import android.content.Context
import android.content.ContextWrapper
import android.content.IntentFilter
import android.content.ServiceConnection
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.ServiceInfo
import android.os.Binder
import android.os.Bundle
import android.os.IBinder
import android.os.Looper
import android.os.Parcel
import com.miui.referrer.IGetAppsReferrerService
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ThreadFactory
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The Samsung and Xiaomi readers reach their libraries by name, so they run
 * here against the real libraries, with a fake Galaxy Store and GetApps
 * behind them. A class or method name a library does not have fails here.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ReflectiveReferrerReaderTest {
    private lateinit var context: Context

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
    }

    @Test
    fun readsTheReferrerThroughSamsungsLibrary() {
        installGalaxyStore(
            galaxyStore(
                Bundle().apply {
                    putString("install_referrer", "adto_click=s")
                    putLong("referrer_click_timestamp", 1_700_000_000_000L)
                    putLong("install_begin_timestamp", 1_700_000_060_000L)
                },
            ),
        )

        val entry = read(SAMSUNG_SPEC)

        assertNothingLeftBound()
        assertEquals("$entry", ReferrerStatus.OK, entry["status"])
        assertEquals("adto_click=s", entry["referrer"])
        assertEquals(1_700_000_000_000L, entry["clickTs"])
        assertEquals(1_700_000_060_000L, entry["installBeginTs"])
    }

    @Test
    fun readsTheReferrerThroughXiaomisLibrary() {
        val answer = Bundle().apply {
            putString("install_referrer", "adto_click=x")
            putLong("referrer_click_timestamp_seconds", 1_700_000_000L)
            putLong("install_begin_timestamp_seconds", 1_700_000_060L)
            putLong("referrer_click_timestamp_server_seconds", 1_700_000_001L)
            putLong("install_begin_timestamp_server_seconds", 1_700_000_061L)
            putString("install_version", "1.2.3")
        }
        installGetApps(
            object : IGetAppsReferrerService.Stub() {
                override fun referrerBundle(request: Bundle?): Bundle = answer
            },
        )

        val entry = read(XIAOMI_SPEC)

        assertNothingLeftBound()
        assertEquals("$entry", ReferrerStatus.OK, entry["status"])
        assertEquals("adto_click=x", entry["referrer"])
        assertEquals(1_700_000_000_000L, entry["clickTs"])
        assertEquals(1_700_000_060_000L, entry["installBeginTs"])
        assertEquals(1_700_000_001_000L, entry["clickServerTs"])
        assertEquals(1_700_000_061_000L, entry["installBeginServerTs"])
        assertEquals("1.2.3", entry["installVersion"])
    }

    @Test
    fun aPhoneWithoutTheStoreAnswersFeatureNotSupported() {
        for (spec in listOf(SAMSUNG_SPEC, XIAOMI_SPEC)) {
            val entry = read(spec)
            assertEquals("${spec.store}: $entry", ReferrerStatus.FEATURE_NOT_SUPPORTED, entry["status"])
        }
    }

    @Test
    fun theNamesWithASilentFallbackExistInTheStoreLibraries() {
        // A wrong disconnect callback or response code name would not show
        // in a read: look them up directly.
        for (spec in listOf(SAMSUNG_SPEC, XIAOMI_SPEC)) {
            Class.forName(spec.listenerClass).getMethod(spec.disconnectedMethod)
            val codes = Class.forName(spec.responseClass)
            for (name in listOf("OK", "SERVICE_DISCONNECTED", "SERVICE_UNAVAILABLE", "FEATURE_NOT_SUPPORTED", "DEVELOPER_ERROR")) {
                codes.getField(name)
            }
        }
    }

    @Test
    fun aGalaxyStoreThatRefusesTheCallIsAnErrorNotACrash() {
        // Samsung's library makes this call from its connection callback and
        // only expects a RemoteException: anything else used to be thrown on
        // the main thread and took the app down.
        installGalaxyStore(refusingGalaxyStore())

        val entry = read(SAMSUNG_SPEC)

        assertEquals("$entry", ReferrerStatus.ERROR, entry["status"])
        assertEquals("SecurityException: not for you", entry["error"])
        assertNothingLeftBound()
    }

    @Test
    fun aSlowGalaxyStoreDoesNotHoldTheMainThread() {
        var calledOnMain: Boolean? = null
        val answer = galaxyStore(Bundle().apply { putString("install_referrer", "adto_click=s") })
        installGalaxyStore(
            object : Binder() {
                override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
                    calledOnMain = Looper.getMainLooper().isCurrentThread
                    return answer.transact(code, data, reply, flags)
                }
            },
        )

        val entry = read(SAMSUNG_SPEC)

        assertEquals("$entry", ReferrerStatus.OK, entry["status"])
        assertEquals("the call blocks until the store returns", false, calledOnMain)
    }

    @Test
    fun aTimeoutWhileSamsungsLibraryIsConnectingNeitherThrowsNorLeaks() {
        installGalaxyStore(galaxyStore(Bundle()))
        // The library asks for the package name between taking the service
        // and calling it: hold it there until the reader has given up and
        // ended the connection, which clears the service under its feet.
        val gaveUp = CountDownLatch(1)
        var connecting: Thread? = null
        val app = context
        val held = object : ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getPackageName(): String {
                connecting = Thread.currentThread()
                gaveUp.await(5, TimeUnit.SECONDS)
                return super.getPackageName()
            }
        }
        var uncaught: Throwable? = null
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { _, t -> uncaught = t }
        try {
            val entry = read(SAMSUNG_SPEC.withTimeout(200), held, onDone = gaveUp::countDown)
            connecting!!.takeIf { it != Thread.currentThread() }?.join(5000)
            shadowOf(Looper.getMainLooper()).idle()

            assertEquals("$entry", ReferrerStatus.TIMEOUT, entry["status"])
            assertNull(uncaught)
            assertNothingLeftBound()
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(previous)
        }
    }

    @Test
    fun aCallbackThreadThatCannotStartIsAnErrorNotACrash() {
        // The connection callback arrives on the main thread and is handed to
        // another one: a process out of threads must not die there either.
        installGalaxyStore(galaxyStore(Bundle()))
        val noThreads = ThreadFactory { throw OutOfMemoryError("unable to create native thread") }

        val entry = read(SAMSUNG_SPEC, threads = noThreads)

        assertEquals("$entry", ReferrerStatus.ERROR, entry["status"])
        assertEquals("OutOfMemoryError: unable to create native thread", entry["error"])
        assertNothingLeftBound()
    }

    @Test
    fun aLibraryCallThatThrowsReportsTheRealCause() {
        // Xiaomi's store is called from getInstallReferrer(), which the
        // reader reaches by reflection: the wrapper exception says nothing.
        installGetApps(
            object : IGetAppsReferrerService.Stub() {
                override fun referrerBundle(request: Bundle?): Bundle = throw SecurityException("not for you")
            },
        )

        val entry = read(XIAOMI_SPEC)

        assertEquals("$entry", ReferrerStatus.ERROR, entry["status"])
        assertEquals("SecurityException: not for you", entry["error"])
        assertNothingLeftBound()
    }

    private fun assertNothingLeftBound() {
        val bound: List<ServiceConnection> = shadowOf(RuntimeEnvironment.getApplication()).boundServiceConnections
        assertTrue("still bound: $bound", bound.isEmpty())
        assertFalse(
            "nothing was ever unbound",
            shadowOf(RuntimeEnvironment.getApplication()).unboundServiceConnections.isEmpty(),
        )
    }

    private fun ReflectiveClientSpec.withTimeout(ms: Long) = ReflectiveClientSpec(
        store, clientClass, listenerClass, responseClass, setupFinishedMethod, disconnectedMethod, ms,
    )

    private fun installGalaxyStore(service: IBinder) = installStore(
        "com.sec.android.app.samsungapps",
        "com.sec.android.app.samsungapps.InstallReferrerAgent",
        "com.sec.android.app.samsungapps.api.InstallReferrerAgent",
        service,
    )

    private fun installGetApps(service: IBinder) = installStore(
        "com.xiaomi.mipicks",
        "com.miui.referrer.GetAppsReferrerInfoService",
        "com.miui.referrer.BIND_GET_INSTALL_REFERRER_SERVICE",
        service,
    )

    /** A Galaxy Store that answers the call with a SecurityException. */
    private fun refusingGalaxyStore(): IBinder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            reply!!.writeException(SecurityException("not for you"))
            return true
        }
    }

    /** A store app new enough for its library, with its referrer service. */
    private fun installStore(packageName: String, serviceClass: String, action: String, service: IBinder) {
        val app = ApplicationInfo().also {
            it.packageName = packageName
            // Samsung's library reads this; Xiaomi's reads the version code.
            it.metaData = Bundle().apply { putInt("com.sec.android.app.samsungapps.InstallReferrerAgent.version", 1) }
        }
        @Suppress("DEPRECATION")
        val info = PackageInfo().also {
            it.packageName = packageName
            it.versionCode = Int.MAX_VALUE
            it.applicationInfo = app
        }
        val component = ComponentName(packageName, serviceClass)
        shadowOf(context.packageManager).apply {
            installPackage(info)
            addOrUpdateService(
                ServiceInfo().also {
                    it.packageName = packageName
                    it.name = serviceClass
                    it.exported = true
                    it.applicationInfo = app
                },
            )
            addIntentFilterForService(component, IntentFilter(action))
        }
        shadowOf(RuntimeEnvironment.getApplication()).setComponentNameAndServiceForBindService(component, service)
    }

    /**
     * Galaxy Store's side of the library's AIDL, written by hand because the
     * library's interface names are obfuscated: read the request, then call
     * the callback it passed with [answer].
     */
    private fun galaxyStore(answer: Bundle): IBinder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            data.enforceInterface("com.sec.android.app.samsungapps.lib.IInstallReferrerAgentAPI")
            if (data.readInt() != 0) Bundle.CREATOR.createFromParcel(data)
            val callback = data.readStrongBinder()
            reply?.writeNoException()
            val out = Parcel.obtain()
            val back = Parcel.obtain()
            try {
                out.writeInterfaceToken("com.sec.android.app.samsungapps.lib.IInstallReferrerAgentResultCallback")
                out.writeInt(1)
                answer.writeToParcel(out, 0)
                callback.transact(IBinder.FIRST_CALL_TRANSACTION, out, back, 0)
            } finally {
                out.recycle()
                back.recycle()
            }
            return true
        }
    }

    /**
     * The reader blocks its thread and the library connects on the main
     * thread, which is this one: read elsewhere and run the main looper.
     */
    private fun read(
        spec: ReflectiveClientSpec,
        from: Context = context,
        threads: ThreadFactory = AdtoDevice.DaemonThreadFactory(),
        onDone: () -> Unit = {},
    ): Map<String, Any> {
        val pool = Executors.newSingleThreadExecutor()
        try {
            val entry = pool.submit<Map<String, Any>> {
                try {
                    ReflectiveReferrerReader(from, spec, threads).read()
                } finally {
                    onDone()
                }
            }
            while (!entry.isDone) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(10)
            }
            return entry.get()
        } finally {
            pool.shutdownNow()
        }
    }
}
