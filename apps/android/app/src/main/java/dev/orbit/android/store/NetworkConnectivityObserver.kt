package dev.orbit.android.store

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Observes Android default network switches (Wi-Fi <-> Cellular <-> VPN) via [ConnectivityManager]
 * and notifies [OrbitMobileCore.onNetworkChanged] so active Noise E2EE sockets reconnect immediately.
 */
class NetworkConnectivityObserver(
    context: Context,
    private val onOfflineStateChanged: (Boolean) -> Unit = {},
    private val onNetworkSwitch: () -> Unit,
) {
    private val connectivityManager =
        context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private val registered = AtomicBoolean(false)
    private val stateLock = Any()

    private var currentNetworkHandle: Long? = null
    private var awaitingInitialHandle: Long? = null
    private var suppressNextMaskSwitchForHandle: Long? = null
    private var currentTransportsMask: Long = 0L
    private var lastOffline: Boolean? = null

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val handle = network.networkHandle
            var emitOffline: Boolean? = null
            var emitSwitch = false
            synchronized(stateLock) {
                if (!registered.get()) return
                val isInitialSameNetwork = awaitingInitialHandle != null && awaitingInitialHandle == handle
                awaitingInitialHandle = null
                val handleChanged = currentNetworkHandle != handle
                currentNetworkHandle = handle
                if (!isInitialSameNetwork && handleChanged) {
                    // Absorb the immediate companion onCapabilitiesChanged transport mask for this
                    // new network handle so a handover emits one reconnect signal instead of 2-3.
                    suppressNextMaskSwitchForHandle = handle
                    emitSwitch = true
                }
                if (lastOffline != false) {
                    lastOffline = false
                    emitOffline = false
                }
            }
            emitOffline?.let(onOfflineStateChanged)
            if (emitSwitch) onNetworkSwitch()
        }

        override fun onLost(network: Network) {
            val handle = network.networkHandle
            var emitOffline: Boolean? = null
            synchronized(stateLock) {
                if (!registered.get()) return
                if (currentNetworkHandle != handle) return
                currentNetworkHandle = null
                awaitingInitialHandle = null
                suppressNextMaskSwitchForHandle = null
                currentTransportsMask = 0L
                if (lastOffline != true) {
                    lastOffline = true
                    emitOffline = true
                }
            }
            emitOffline?.let(onOfflineStateChanged)
        }

        override fun onUnavailable() {
            var emitOffline: Boolean? = null
            synchronized(stateLock) {
                if (!registered.get()) return
                currentNetworkHandle = null
                awaitingInitialHandle = null
                suppressNextMaskSwitchForHandle = null
                currentTransportsMask = 0L
                if (lastOffline != true) {
                    lastOffline = true
                    emitOffline = true
                }
            }
            emitOffline?.let(onOfflineStateChanged)
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            val handle = network.networkHandle
            val online = isNetworkOnline(capabilities)
            val mask = computeTransportsMask(capabilities)
            var emitOffline: Boolean? = null
            var emitSwitch = false
            synchronized(stateLock) {
                if (!registered.get()) return
                val activeHandle = currentNetworkHandle
                if (activeHandle != null && activeHandle != handle) {
                    // Ignore capability updates for stale networks after handover.
                    return
                }
                val offline = !online
                val prevOffline = lastOffline
                if (activeHandle == null) {
                    if (!online) {
                        if (prevOffline != true) {
                            lastOffline = true
                            emitOffline = true
                        }
                    } else {
                        currentNetworkHandle = handle
                        currentTransportsMask = mask
                        if (prevOffline != false) {
                            lastOffline = false
                            emitOffline = false
                        }
                        emitSwitch = prevOffline == true
                    }
                } else {
                    if (prevOffline != offline) {
                        lastOffline = offline
                        emitOffline = offline
                    }
                    val suppressed = suppressNextMaskSwitchForHandle == handle
                    if (suppressed) {
                        suppressNextMaskSwitchForHandle = null
                    }
                    val prevMask = currentTransportsMask
                    currentTransportsMask = mask
                    val recoveredFromOffline = prevOffline == true && online
                    val transportChanged = online && prevMask != 0L && mask != 0L && prevMask != mask
                    emitSwitch = !suppressed && (recoveredFromOffline || transportChanged)
                }
            }
            emitOffline?.let(onOfflineStateChanged)
            if (emitSwitch) onNetworkSwitch()
        }
    }

    fun start() {
        val cm = connectivityManager ?: return
        if (registered.compareAndSet(false, true)) {
            runCatching {
                val active = cm.activeNetwork
                val caps = active?.let { cm.getNetworkCapabilities(it) }
                val online = isNetworkOnline(caps)
                val mask = computeTransportsMask(caps)
                synchronized(stateLock) {
                    if (active != null && online) {
                        val handle = active.networkHandle
                        currentNetworkHandle = handle
                        awaitingInitialHandle = handle
                        currentTransportsMask = mask
                    } else {
                        currentNetworkHandle = null
                        awaitingInitialHandle = null
                        currentTransportsMask = 0L
                    }
                    suppressNextMaskSwitchForHandle = null
                    lastOffline = !online
                }
                onOfflineStateChanged(!online)
                cm.registerDefaultNetworkCallback(callback)
            }.onFailure {
                synchronized(stateLock) {
                    resetStateLocked()
                }
                registered.set(false)
            }
        }
    }

    fun stop() {
        val cm = connectivityManager ?: return
        if (registered.compareAndSet(true, false)) {
            runCatching {
                cm.unregisterNetworkCallback(callback)
            }
            synchronized(stateLock) {
                resetStateLocked()
            }
        }
    }

    private fun resetStateLocked() {
        currentNetworkHandle = null
        awaitingInitialHandle = null
        suppressNextMaskSwitchForHandle = null
        currentTransportsMask = 0L
        lastOffline = null
    }

    private fun isNetworkOnline(capabilities: NetworkCapabilities?): Boolean =
        capabilities != null &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED)

    private fun computeTransportsMask(capabilities: NetworkCapabilities?): Long {
        if (capabilities == null) return 0L
        var mask = 0L
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) mask = mask or (1L shl 0)
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) mask = mask or (1L shl 1)
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) mask = mask or (1L shl 2)
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) mask = mask or (1L shl 3)
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH)) mask = mask or (1L shl 4)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_USB)
        ) {
            mask = mask or (1L shl 5)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM &&
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_SATELLITE)
        ) {
            mask = mask or (1L shl 6)
        }
        return mask
    }
}
