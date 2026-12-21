package app.pairline.android.link

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelUuid
import app.pairline.android.log.Log
import app.pairline.android.protocol.BleFragmenter
import app.pairline.android.protocol.BleReassembler
import app.pairline.android.protocol.ProtocolException
import app.pairline.android.telephony.Perms
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

/**
 * BLE peripheral (PROTOCOL.md, "BLE"): advertises the Pairline service and serves `rx` (write without
 * response, iPhone → bridge), `tx` (notify, bridge → iPhone) and `id` (read, the 8-byte device id).
 * Frames are fragmented to the negotiated ATT payload; the next notification goes out only after
 * onNotificationSent. Everything runs on one handler thread.
 */
@SuppressLint("MissingPermission") // callers check Perms.BLUETOOTH before start()
class BleTransport(
    private val context: Context,
    private val listener: ConnectionListener,
    private val deviceId: () -> ByteArray,
    private val onStatus: (BluetoothStatus, advertising: Boolean) -> Unit,
) : LinkTransport {
    override val kind = TransportKind.BLUETOOTH

    private val thread = HandlerThread("pairline-ble").apply { start() }
    private val handler = Handler(thread.looper)
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private var server: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var advertising = false
    private var txCharacteristic: BluetoothGattCharacteristic? = null
    private val connections = HashMap<String, BleConnection>()
    private val labels = AtomicInteger(1)

    override fun start() {
        handler.post { startInternal() }
    }

    override fun stop() {
        handler.post { stopInternal() }
    }

    private fun startInternal() {
        if (server != null) return
        val adapter = manager?.adapter
        when {
            adapter == null -> return onStatus(BluetoothStatus.UNSUPPORTED, false)
            !Perms.allGranted(context, Perms.BLUETOOTH) -> return onStatus(BluetoothStatus.NO_PERMISSION, false)
            !adapter.isEnabled -> return onStatus(BluetoothStatus.OFF, false)
        }
        val s = try {
            manager!!.openGattServer(context, callback)
        } catch (e: SecurityException) {
            Log.w(TAG, "can't open the GATT server", e)
            return onStatus(BluetoothStatus.NO_PERMISSION, false)
        }
        if (s == null) {
            Log.w(TAG, "openGattServer returned null")
            return onStatus(BluetoothStatus.ADVERTISE_FAILED, false)
        }
        server = s
        val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val rx = BluetoothGattCharacteristic(
            RX_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        val tx = BluetoothGattCharacteristic(
            TX_UUID,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        tx.addDescriptor(
            BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        val id = BluetoothGattCharacteristic(
            ID_UUID,
            BluetoothGattCharacteristic.PROPERTY_READ,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        service.addCharacteristic(rx)
        service.addCharacteristic(tx)
        service.addCharacteristic(id)
        txCharacteristic = tx
        s.addService(service) // advertising starts in onServiceAdded
        onStatus(BluetoothStatus.ON, false)
    }

    private fun startAdvertising() {
        val adapter = manager?.adapter ?: return
        val adv = adapter.bluetoothLeAdvertiser
        if (adv == null) {
            Log.w(TAG, "this phone can't advertise over BLE")
            onStatus(BluetoothStatus.UNSUPPORTED, false)
            return
        }
        advertiser = adv
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)
            .build()
        // Only the service UUID: no device name, so the advertisement says nothing about the user.
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .build()
        try {
            adv.startAdvertising(settings, data, advertiseCallback)
        } catch (e: SecurityException) {
            onStatus(BluetoothStatus.NO_PERMISSION, false)
        }
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            handler.post {
                advertising = true
                Log.i(TAG, "advertising")
                onStatus(BluetoothStatus.ON, true)
            }
        }

        override fun onStartFailure(errorCode: Int) {
            handler.post {
                advertising = false
                if (errorCode == ADVERTISE_FAILED_ALREADY_STARTED) {
                    advertising = true
                    onStatus(BluetoothStatus.ON, true)
                    return@post
                }
                Log.w(TAG, "advertising failed (code $errorCode)")
                onStatus(BluetoothStatus.ADVERTISE_FAILED, false)
                // Some chips can't advertise while connected; retry later.
                handler.postDelayed({ resumeAdvertisingIfIdle() }, 30_000)
            }
        }
    }

    /** Every LE link of this phone (the GATT server hears all of them), and those that used the Pairline service. */
    private val links = HashSet<String>()
    private val claimed = HashSet<String>()

    /**
     * Stops advertising while a phone is connected. Android advertises again right after a connection, under a new
     * random address. An iPhone still looking for its bridge takes that for another bridge and connects to it too,
     * and some phones (Galaxy Note 8, Android 9) then drop the first link, over and over (D-039). Advertising
     * resumes when the link ends, or after [UNCLAIMED_LINK_MS] if the link never used the Pairline service (a watch
     * or earbuds connecting to this phone mustn't hide the bridge).
     */
    private fun onLinkUp(device: BluetoothDevice) {
        if (server == null) return
        links += device.address
        if (advertising) {
            runCatching { advertiser?.stopAdvertising(advertiseCallback) }
            advertising = false
            onStatus(BluetoothStatus.ON, false)
        }
        handler.postDelayed({ resumeAdvertisingIfIdle() }, UNCLAIMED_LINK_MS)
    }

    /** The device read `id`, subscribed or wrote: it's a Pairline central, so stay hidden while it's connected. */
    private fun claim(device: BluetoothDevice) {
        if (device.address in links) {
            claimed += device.address
            holdLeLink(device)
        }
    }

    /** LE links this phone holds, as a GATT client, to each connected iPhone ([holdLeLink]). */
    private val held = HashMap<String, BluetoothGatt>()
    private val holdAttempts = HashMap<String, Int>()

    /**
     * Holds an LE link to a connected iPhone for as long as it's connected. When the two phones are also paired over
     * classic Bluetooth (e.g. for Bluetooth tethering), iOS may run Pairline's GATT connection over the classic link
     * and move it to LE as soon as an LE link appears, which ends the session each time ("the bridge's service went
     * away" on the iPhone, again and again). With this phone holding an LE link, iOS keeps the session on LE. Over an
     * LE connection this rides the existing link and changes nothing. It's released only when the iPhone disconnects,
     * so it never ends a session itself. Nothing is read or written over it.
     */
    private fun holdLeLink(device: BluetoothDevice) {
        if (device.address in held || server == null) return
        val gatt = try {
            device.connectGatt(context, false, holdCallback, BluetoothDevice.TRANSPORT_LE)
        } catch (e: SecurityException) {
            null
        } ?: return
        held[device.address] = gatt
        Log.i(TAG, "holding an LE link to the iPhone")
    }

    private fun releaseLeLink(address: String) {
        holdAttempts.remove(address)
        held.remove(address)?.let { runCatching { it.close() } }
    }

    private val holdCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            if (newState != BluetoothProfile.STATE_DISCONNECTED) return
            handler.post {
                val address = gatt.device.address
                if (held[address] !== gatt) return@post
                held.remove(address)
                runCatching { gatt.close() }
                // The iPhone is still connected (e.g. the LE connection attempt timed out): try again a few times.
                val tries = (holdAttempts[address] ?: 0) + 1
                holdAttempts[address] = tries
                Log.i(TAG, "LE link hold ended (status $status, try $tries)")
                if (address in claimed && tries < MAX_HOLD_ATTEMPTS) {
                    handler.postDelayed({ if (address in claimed) holdLeLink(gatt.device) }, HOLD_RETRY_MS)
                }
            }
        }
    }

    private fun resumeAdvertisingIfIdle() {
        if (server == null || advertising || claimed.isNotEmpty()) return
        startAdvertising()
    }

    /**
     * While call audio runs inside the Bluetooth session (D-072): asks for Android's fastest connection to the iPhone
     * (high connection priority, about 11–15 ms between connection events instead of 30–50) and the 2M PHY, then back
     * to balanced. The connection priority can only be asked for through a GATT client, which [holdLeLink] keeps
     * anyway; the iPhone decides what it accepts.
     */
    fun setLowLatency(on: Boolean) {
        handler.post {
            val priority = if (on) BluetoothGatt.CONNECTION_PRIORITY_HIGH else BluetoothGatt.CONNECTION_PRIORITY_BALANCED
            for ((address, gatt) in held) {
                val asked = runCatching { gatt.requestConnectionPriority(priority) }.getOrDefault(false)
                if (on && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    // Phones without LE 2M keep 1M; Android just ignores the wish. Android 7 has 1M only (D-112).
                    runCatching {
                        gatt.setPreferredPhy(BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK,
                            BluetoothDevice.PHY_OPTION_NO_PREFERRED)
                    }
                    connections[address]?.device?.let { device ->
                        runCatching {
                            server?.setPreferredPhy(device, BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK,
                                BluetoothDevice.PHY_OPTION_NO_PREFERRED)
                        }
                    }
                }
                Log.i(TAG, "call audio ${if (on) "started" else "ended"}: asked for ${if (on) "high" else "balanced"} " +
                    "connection priority (${if (asked) "accepted by Android" else "refused"})")
            }
            if (held.isEmpty() && on) Log.i(TAG, "call audio started without an LE link hold; connection priority unchanged")
        }
    }

    private fun stopInternal() {
        runCatching { advertiser?.stopAdvertising(advertiseCallback) }
        advertising = false
        advertiser = null
        for (c in connections.values.toList()) c.disconnect("Bluetooth link stopped")
        connections.clear()
        subscribed.clear()
        links.clear()
        claimed.clear()
        for (address in held.keys.toList()) releaseLeLink(address)
        runCatching { server?.close() }
        server = null
        txCharacteristic = null
        // Keep "off" visible when Bluetooth itself was turned off.
        onStatus(if (manager?.adapter?.isEnabled == true) BluetoothStatus.UNKNOWN else BluetoothStatus.OFF, false)
    }

    /** Notification subscriptions are per link (the CCCD), so they outlive a closed session on the same link. */
    private val subscribed = HashSet<String>()

    /**
     * The connection for a device that talks to Pairline. Created on first use, not on every LE connection:
     * Android reports the phone's watch or earbuds connecting too, and those must never get a session.
     */
    private fun connectionFor(device: BluetoothDevice): BleConnection? {
        if (server == null) return null
        return connections.getOrPut(device.address) { BleConnection(device, "ble#${labels.getAndIncrement()}") }
    }

    private val callback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            handler.post {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    startAdvertising()
                } else {
                    Log.w(TAG, "adding the GATT service failed ($status)")
                    onStatus(BluetoothStatus.ADVERTISE_FAILED, false)
                }
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            // Sessions start on first use; a new link only pauses advertising.
            when (newState) {
                BluetoothProfile.STATE_CONNECTED -> handler.post { onLinkUp(device) }
                BluetoothProfile.STATE_DISCONNECTED -> handler.post {
                    subscribed.remove(device.address)
                    mtus.remove(device.address)
                    links.remove(device.address)
                    claimed.remove(device.address)
                    releaseLeLink(device.address)
                    connections[device.address]?.disconnect("Bluetooth disconnected (status $status)", linkGone = true)
                    resumeAdvertisingIfIdle()
                }
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            handler.post { mtus[device.address] = mtu }
        }

        override fun onPhyUpdate(device: BluetoothDevice, txPhy: Int, rxPhy: Int, status: Int) {
            Log.d(TAG, "PHY update: tx $txPhy, rx $rxPhy (status $status)")
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic,
        ) {
            val s = server ?: return
            if (characteristic.uuid == ID_UUID) {
                handler.post { claim(device) }
                val id = deviceId()
                val value = if (offset < id.size) id.copyOfRange(offset, id.size) else ByteArray(0)
                s.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value)
            } else {
                s.sendResponse(device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, offset, null)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            val ok = characteristic.uuid == RX_UUID && !preparedWrite && offset == 0 && value != null
            if (responseNeeded) {
                server?.sendResponse(
                    device,
                    requestId,
                    if (ok) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_WRITE_NOT_PERMITTED,
                    offset,
                    null,
                )
            }
            if (!ok) return
            val bytes = value!!.copyOf()
            handler.post {
                claim(device)
                connectionFor(device)?.onFragment(bytes)
            }
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor,
        ) {
            val value = if (device.address in subscribed) {
                BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            } else {
                BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
            }
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, value)
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            val ok = descriptor.uuid == CCCD_UUID && value != null && value.size == 2
            if (responseNeeded) {
                server?.sendResponse(
                    device,
                    requestId,
                    if (ok) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_WRITE_NOT_PERMITTED,
                    offset,
                    null,
                )
            }
            if (!ok) return
            val enable = (value!![0].toInt() and 0x01) != 0
            handler.post {
                claim(device)
                if (enable) {
                    subscribed += device.address
                    connectionFor(device)?.pump()
                } else {
                    subscribed -= device.address
                }
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            handler.post { connections[device.address]?.onSent(status) }
        }
    }

    /** Negotiated MTU per link. */
    private val mtus = HashMap<String, Int>()

    /**
     * One iPhone link. Everything runs on the handler thread. An object is "current" while it's the one in
     * [connections] for its address; once disconnected it's dead, so a late retry or delayed close can never touch
     * a newer link from the same address.
     */
    private inner class BleConnection(val device: BluetoothDevice, override val label: String) : LinkConnection {
        override val kind = TransportKind.BLUETOOTH
        private var opened = false
        private var alive = true
        private var closing = false
        private var inFlight = false

        /** Frames waiting to start, each as its fragments. */
        private val queue = ArrayDeque<List<ByteArray>>()

        /** What's left of the frame being sent: fragments of two frames never interleave (PROTOCOL.md, "BLE"). */
        private val sending = ArrayDeque<ByteArray>()

        /** Call audio (D-072): pulled at each frame boundary, ahead of [queue]. */
        private var media: MediaFrameSource? = null
        private val reassembler = BleReassembler()

        override val pullsMedia: Boolean get() = true

        override fun mediaReady(source: MediaFrameSource) {
            handler.post {
                if (closing || !current) return@post
                media = source
                pump()
            }
        }

        private fun fragmentsOf(frame: ByteArray): List<ByteArray>? {
            val payload = BleFragmenter.payloadFor(mtus[device.address] ?: 23)
            return try {
                BleFragmenter.fragment(frame, payload)
            } catch (e: IllegalArgumentException) {
                Log.w(TAG, "$label: can't send a frame of ${frame.size} bytes", e)
                disconnect("frame too large")
                null
            }
        }

        private val current: Boolean get() = alive && connections[device.address] === this

        /** The session starts when the device first writes to `rx` (or subscribes to `tx`). */
        private fun ensureOpened() {
            if (opened || !current) return
            opened = true
            listener.onOpened(this)
        }

        override fun send(frame: ByteArray) {
            handler.post {
                if (closing || !current) return@post
                queue.addLast(fragmentsOf(frame) ?: return@post)
                pump()
            }
        }

        private val idle: Boolean get() = queue.isEmpty() && sending.isEmpty() && !inFlight

        /** Disconnects once frames already queued (such as a final `unpair`) are sent, or after 2 s at most. */
        override fun close() {
            handler.post {
                if (closing || !current) return@post
                closing = true
                media = null
                if (idle) {
                    disconnect("closed by the bridge")
                } else {
                    handler.postDelayed({ disconnect("closed by the bridge") }, 2_000)
                }
            }
        }

        /**
         * Ends this connection now: forgets it, tells the session, and drops the link. A GATT server can't drop a
         * link the iPhone opened with cancelConnection() alone; connect() first gives this app a hold on it.
         */
        fun disconnect(reason: String, linkGone: Boolean = false) {
            if (!alive) return
            alive = false
            queue.clear()
            sending.clear()
            media = null
            if (connections[device.address] === this) connections.remove(device.address)
            if (!linkGone) {
                runCatching {
                    server?.connect(device, false)
                    server?.cancelConnection(device)
                }
            }
            if (opened) listener.onClosed(this, reason)
        }

        fun onFragment(bytes: ByteArray) {
            ensureOpened()
            if (!current || closing) return
            val frame = try {
                reassembler.accept(bytes)
            } catch (e: ProtocolException) {
                Log.w(TAG, "$label: bad fragment (${e.message})")
                reassembler.reset()
                disconnect("bad fragment")
                return
            } ?: return
            listener.onFrame(this, frame)
        }

        fun pump() {
            ensureOpened()
            if (!current || inFlight || device.address !in subscribed) return
            if (sending.isEmpty()) {
                // A frame boundary: call audio first, then the frames waiting in order.
                val audio = if (closing) null else media?.nextFrame()
                val frame = audio?.let { fragmentsOf(it) ?: return } ?: queue.removeFirstOrNull() ?: return
                sending.addAll(frame)
            }
            val next = sending.first()
            val s = server ?: return
            val tx = txCharacteristic ?: return
            val ok = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    s.notifyCharacteristicChanged(device, tx, false, next) == BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    tx.value = next
                    @Suppress("DEPRECATION")
                    s.notifyCharacteristicChanged(device, tx, false)
                }
            } catch (e: RuntimeException) {
                // A rejected notification (bad length, link gone, permission revoked) ends this link, not the app.
                Log.w(TAG, "$label: notification rejected", e)
                disconnect("notification rejected")
                return
            }
            if (ok) {
                sending.removeFirst()
                inFlight = true
            } else {
                // The stack is busy; try again shortly.
                handler.postDelayed({ pump() }, 20)
            }
        }

        fun onSent(status: Int) {
            inFlight = false
            if (status != BluetoothGatt.GATT_SUCCESS) {
                // A frame is now cut short; the iPhone can't recover this session.
                Log.w(TAG, "$label: notification failed ($status)")
                disconnect("notification failed")
                return
            }
            pump()
            if (closing && idle) disconnect("closed by the bridge")
        }
    }

    companion object {
        private const val TAG = "ble"
        private const val UNCLAIMED_LINK_MS = 8_000L
        private const val HOLD_RETRY_MS = 5_000L
        private const val MAX_HOLD_ATTEMPTS = 6
        val SERVICE_UUID: UUID = UUID.fromString("8CC09D09-4084-4E91-A358-A153EB79D422")
        val RX_UUID: UUID = UUID.fromString("15347F70-79F0-40C4-92DE-ED6612B4CE5F")
        val TX_UUID: UUID = UUID.fromString("8A38CBD3-5771-4174-9C10-7EB7FD219E6B")
        val ID_UUID: UUID = UUID.fromString("CFFC7A8D-1012-4A2D-B52F-50A9E32F8B32")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        fun isBluetoothOn(context: Context): Boolean =
            context.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true

        fun hasBluetooth(context: Context): Boolean =
            context.getSystemService(BluetoothManager::class.java)?.adapter != null
    }
}
