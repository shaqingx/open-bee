package dev.openbee.recorder.protocol

import android.bluetooth.le.ScanRecord
import android.content.Context
import android.os.ParcelUuid
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID

object BeeProtocol {
    val SERVICE_UUID: UUID = UUID.fromString("03D5D5C4-A86C-11EE-9D89-8F2089A49E7E")
    val ADVERTISED_SERVICE_UUID: UUID = UUID.fromString("0000D5C4-0000-1000-8000-00805F9B34FB")
    val CONTROL_CHARACTERISTIC_UUID: UUID = UUID.fromString("05E1F93C-D8D0-5ED8-DD88-379E4C1A3E3E")
    val AUDIO_CHARACTERISTIC_UUID: UUID = UUID.fromString("B189A505-A86C-11EE-A5FB-8F2089A49E7E")
    val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB")

    const val ADVERTISED_NAME = "Bee"
    const val LEGACY_COMPANY_ID = 0xBEEE
    const val FRONTIER_COMPANY_ID = 0xBEEF

    enum class DeviceState(val rawValue: Int, val label: String) {
        MUTE(0, "静音 (MUTE)"),
        RECORDING(1, "录音中 (RECORDING)"),
        SLEEP_HW_VAD(2, "硬件休眠 (HW_VAD)"),
        POWER_OFF(3, "已关机 (POWER_OFF)"),
        SLEEP_SW_VAD(4, "软件休眠 (SW_VAD)");

        companion object {
            fun fromRaw(v: Int): DeviceState? = entries.firstOrNull { it.rawValue == v }
        }
    }

    enum class CodecType(val rawValue: Int, val label: String) {
        OPUS(0, "OPUS"),
        AAC(1, "AAC"),
        UNKNOWN(255, "UNKNOWN");

        companion object {
            fun fromRaw(v: Int): CodecType = entries.firstOrNull { it.rawValue == v } ?: UNKNOWN
        }
    }

    object Cmd {
        const val GET_FIRMWARE_VERSION = 0xC005
        const val SET_DEVICE_STATE = 0xC006
        const val SET_BITRATE = 0xC008
        const val GET_BITRATE = 0xC009
        const val GET_DEVICE_STATE = 0xC00A
        const val GET_DEVICE_ID = 0xC00E
        const val GET_BATTERY_AND_CHARGE_STATE = 0xC00F
        const val SET_BRIGHTNESS = 0xC016
        const val GET_BRIGHTNESS = 0xC017
        const val SET_ENCRYPTION_KEY = 0xC018
        const val GET_SESSION_NONCE = 0xC019
        const val GET_SECURE_IDS = 0xC01B
    }

    object RespCode {
        const val OK = 0x8000
        const val ERROR = 0x8001
        const val INVALID_PARAM = 0x8002
        const val UNKNOWN_MESSAGE = 0x8003
        const val SET_ENCRYPTION_KEY_RESPONSE = 0x8004
        const val EVENT_BUTTON_DOUBLE_PRESS = 0xA001
        const val EVENT_BUTTON_HOLD = 0xA002
        const val EVENT_DEVICE_STATE = 0xA003
        const val EVENT_BATTERY_LEVEL = 0xA004
        const val EVENT_CHARGING = 0xA005
    }

    data class Notification(
        val code: Int,
        val echoedCommand: Int?,
        val payload: ByteArray
    )

    data class BatteryReading(
        val percentage: Int,
        val millivolts: Int?,
        val isCharging: Boolean?,
        val rawHex: String
    )

    data class AdvertisementMatch(
        val matched: Boolean,
        val bondedFlag: Int?
    )

    fun encode(command: Int, payload: ByteArray = ByteArray(0)): ByteArray {
        val out = ByteArray(2 + payload.size)
        out[0] = (command and 0xFF).toByte()
        out[1] = ((command ushr 8) and 0xFF).toByte()
        if (payload.isNotEmpty()) {
            System.arraycopy(payload, 0, out, 2, payload.size)
        }
        return out
    }

    fun reqSetEncryptionKey(token: ByteArray) = encode(Cmd.SET_ENCRYPTION_KEY, token)
    fun reqGetSessionNonce() = encode(Cmd.GET_SESSION_NONCE)
    fun reqGetDeviceState() = encode(Cmd.GET_DEVICE_STATE)
    fun reqSetDeviceState(state: DeviceState) = encode(Cmd.SET_DEVICE_STATE, byteArrayOf(state.rawValue.toByte()))
    fun reqGetDeviceID() = encode(Cmd.GET_DEVICE_ID)
    fun reqGetFirmwareVersion() = encode(Cmd.GET_FIRMWARE_VERSION)
    fun reqGetBatteryAndChargeState() = encode(Cmd.GET_BATTERY_AND_CHARGE_STATE)

    fun reqGetBrightness() = encode(Cmd.GET_BRIGHTNESS, byteArrayOf(1))
    fun reqSetBrightness(brightness: Int): ByteArray {
        val clamped = brightness.coerceIn(0, 100)
        return encode(Cmd.SET_BRIGHTNESS, byteArrayOf(1, clamped.toByte()))
    }

    fun decodeBrightness(payload: ByteArray): Int? {
        if (payload.isEmpty()) return null
        return payload[0].toInt() and 0xFF
    }

    fun reqGetBitrate() = encode(Cmd.GET_BITRATE)
    fun reqSetBitrate(bps: Int): ByteArray {
        val clamped = bps.coerceIn(4000, 64000)
        val buf = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(clamped).array()
        return encode(Cmd.SET_BITRATE, buf)
    }

    fun decodeBitrate(payload: ByteArray): Int? {
        if (payload.size < 4) return null
        return ByteBuffer.wrap(payload, 0, 4).order(ByteOrder.LITTLE_ENDIAN).int
    }

    fun decode(data: ByteArray): Notification? {
        if (data.size < 2) return null
        val code = (data[0].toInt() and 0xFF) or ((data[1].toInt() and 0xFF) shl 8)
        return if (code == RespCode.OK && data.size >= 4) {
            val echoed = (data[2].toInt() and 0xFF) or ((data[3].toInt() and 0xFF) shl 8)
            Notification(code, echoed, data.copyOfRange(4, data.size))
        } else {
            Notification(code, null, data.copyOfRange(2, data.size))
        }
    }

    fun decodeDeviceState(payload: ByteArray): Pair<DeviceState?, CodecType> {
        if (payload.size < 2) return null to CodecType.UNKNOWN
        val st = DeviceState.fromRaw(payload[0].toInt() and 0xFF)
        val codec = CodecType.fromRaw(payload[1].toInt() and 0xFF)
        return st to codec
    }

    fun decodeDeviceID(payload: ByteArray): String? {
        if (payload.size < 8) return null
        val bb = ByteBuffer.wrap(payload, 0, 8).order(ByteOrder.LITTLE_ENDIAN)
        val lo = bb.int.toUInt()
        val hi = bb.int.toUInt()
        return String.format("%08X%08X", hi.toLong(), lo.toLong())
    }

    fun decodeBattery(payload: ByteArray, includesChargingByte: Boolean = true): BatteryReading? {
        if (payload.isEmpty()) return null
        val rawHex = payload.toHexString()

        if (payload.size >= 3) {
            val mv = (payload[0].toInt() and 0xFF) or ((payload[1].toInt() and 0xFF) shl 8)
            val charging = (payload[2].toInt() and 0xFF) != 0
            if (mv in 2500..4600) {
                return BatteryReading(
                    percentage = frontierPercentage(mv),
                    millivolts = mv,
                    isCharging = charging,
                    rawHex = rawHex
                )
            }
            return BatteryReading(
                percentage = (payload[0].toInt() and 0xFF).coerceIn(0, 100),
                millivolts = null,
                isCharging = (payload[1].toInt() and 0xFF) != 0,
                rawHex = rawHex
            )
        }

        if (payload.size == 2) {
            val mv = (payload[0].toInt() and 0xFF) or ((payload[1].toInt() and 0xFF) shl 8)
            if (mv in 2500..4600) {
                return BatteryReading(
                    percentage = frontierPercentage(mv),
                    millivolts = mv,
                    isCharging = null,
                    rawHex = rawHex
                )
            }
            return BatteryReading(
                percentage = (payload[0].toInt() and 0xFF).coerceIn(0, 100),
                millivolts = null,
                isCharging = if (includesChargingByte) (payload[1].toInt() and 0xFF) != 0 else null,
                rawHex = rawHex
            )
        }

        return BatteryReading(
            percentage = (payload[0].toInt() and 0xFF).coerceIn(0, 100),
            millivolts = null,
            isCharging = null,
            rawHex = rawHex
        )
    }

    /**
     * Piecewise-linear single-cell 4.35V/4.37V LiHV discharge curve calibrated against real
     * Bee Frontier Rev D full-charge termination (EOC measured at 4369 mV resting).
     */
    fun frontierPercentage(mv: Int): Int {
        val points = arrayOf(
            3400 to 0,
            3550 to 5,
            3660 to 10,
            3730 to 20,
            3790 to 35,
            3860 to 50,
            3950 to 65,
            4060 to 80,
            4200 to 92,
            4350 to 100
        )
        if (mv <= points.first().first) return 0
        if (mv >= points.last().first) return 100
        for (i in 0 until points.size - 1) {
            val (v0, p0) = points[i]
            val (v1, p1) = points[i + 1]
            if (mv in v0..v1) {
                val ratio = (mv - v0).toDouble() / (v1 - v0).toDouble()
                return Math.round(p0 + ratio * (p1 - p0)).toInt()
            }
        }
        return 50
    }

    fun looksLikeBee(name: String?, scanRecord: ScanRecord?): AdvertisementMatch {
        if (scanRecord != null) {
            val mfgFrontier = scanRecord.getManufacturerSpecificData(FRONTIER_COMPANY_ID)
            if (mfgFrontier != null) {
                // Frontier mfg payload after 2-byte company ID is 11 bytes: deviceId(8) + 0x01 + hwRev + bondedFlags
                val bonded = if (mfgFrontier.size >= 11) (mfgFrontier[10].toInt() and 0x01) else null
                return AdvertisementMatch(true, bonded)
            }
            val mfgLegacy = scanRecord.getManufacturerSpecificData(LEGACY_COMPANY_ID)
            if (mfgLegacy != null) {
                return AdvertisementMatch(true, null)
            }
            val uuids = scanRecord.serviceUuids
            if (uuids != null && (uuids.contains(ParcelUuid(ADVERTISED_SERVICE_UUID)) || uuids.contains(ParcelUuid(SERVICE_UUID)))) {
                return AdvertisementMatch(true, null)
            }
            if (scanRecord.deviceName == ADVERTISED_NAME) {
                return AdvertisementMatch(true, null)
            }
        }
        if (name == ADVERTISED_NAME) {
            return AdvertisementMatch(true, null)
        }
        return AdvertisementMatch(false, null)
    }
}

data class BeeSecrets(
    val deviceIdHex: String,
    val sealedTokenHex: String,
    val aesCtrKeyHex: String
) {
    val sealedToken: ByteArray? get() = sealedTokenHex.hexToByteArray()
    val aesCtrKey: ByteArray? get() = aesCtrKeyHex.hexToByteArray()

    companion object {
        private fun storedFile(context: Context): java.io.File {
            val dir = java.io.File(context.filesDir, "BeeData").apply { mkdirs() }
            return java.io.File(dir, "device_secrets.json")
        }

        fun loadBestAvailable(context: Context): BeeSecrets? {
            val f = storedFile(context)
            if (f.exists()) {
                val parsed = runCatching { parseAndValidate(f.readText(Charsets.UTF_8)).getOrNull() }.getOrNull()
                if (parsed != null) return parsed
            }
            return loadFromAssets(context)
        }

        fun loadFromAssets(context: Context): BeeSecrets? {
            return try {
                val jsonText = context.assets.open("device_secrets.json").bufferedReader().use { it.readText() }
                parseAndValidate(jsonText).getOrNull()
            } catch (_: Exception) {
                null
            }
        }

        fun parseAndValidate(jsonText: String): Result<BeeSecrets> {
            return try {
                val obj = JSONObject(jsonText.trim())
                val rawToken = obj.optString("sealed_token_hex", "")
                    .trim()
                    .replace(" ", "")
                    .replace("\n", "")
                    .lowercase()
                if (rawToken.isEmpty()) {
                    return Result.failure(IllegalArgumentException("缺少 sealed_token_hex 字段。"))
                }
                val tokenBytes = rawToken.hexToByteArray()
                if (tokenBytes == null || tokenBytes.size < 28 ||
                    tokenBytes[0] != 'S'.code.toByte() ||
                    tokenBytes[1] != 'K'.code.toByte() ||
                    tokenBytes[2] != 'V'.code.toByte() ||
                    tokenBytes[3] != '1'.code.toByte()
                ) {
                    return Result.failure(
                        IllegalArgumentException("sealed_token_hex 格式异常（应为以 534b5631 ('SKV1') 开头的 108 字节十六进制字符串）。")
                    )
                }

                val derivedDeviceId = BeeProtocol.decodeDeviceID(tokenBytes.copyOfRange(4, 12)) ?: ""
                val derivedKeyHex = tokenBytes.copyOfRange(12, 28).toHexString()

                val rawKey = obj.optString("aes_ctr_key_hex", "")
                    .trim()
                    .replace(" ", "")
                    .replace("\n", "")
                    .lowercase()
                val finalKey = rawKey.ifEmpty { derivedKeyHex }
                val keyBytes = finalKey.hexToByteArray()
                if (finalKey.length != 32 || keyBytes == null || keyBytes.size != 16) {
                    return Result.failure(IllegalArgumentException("aes_ctr_key_hex 长度异常（应为 32 位十六进制字符串）。"))
                }

                val rawDeviceId = obj.optString("device_id_hex", "").trim().uppercase()
                val finalDeviceId = rawDeviceId.ifEmpty { derivedDeviceId }

                Result.success(
                    BeeSecrets(
                        deviceIdHex = finalDeviceId,
                        sealedTokenHex = rawToken,
                        aesCtrKeyHex = finalKey
                    )
                )
            } catch (_: Exception) {
                Result.failure(IllegalArgumentException("不是合法的 JSON 格式，请检查粘贴或选择的文件内容。"))
            }
        }

        fun saveToLocalStorage(context: Context, secrets: BeeSecrets) {
            val obj = JSONObject().apply {
                put("device_id_hex", secrets.deviceIdHex)
                put("sealed_token_hex", secrets.sealedTokenHex)
                put("aes_ctr_key_hex", secrets.aesCtrKeyHex)
            }
            val target = storedFile(context)
            val tmp = java.io.File(target.parentFile, "device_secrets.json.tmp")
            tmp.writeText(obj.toString(2) + "\n", Charsets.UTF_8)
            if (!tmp.renameTo(target)) {
                target.writeText(obj.toString(2) + "\n", Charsets.UTF_8)
                tmp.delete()
            }
        }

        fun clearLocalStorage(context: Context) {
            storedFile(context).delete()
        }
    }
}

fun ByteArray.toHexString(): String = joinToString("") { "%02x".format(it.toInt() and 0xFF) }

fun String.hexToByteArray(): ByteArray? {
    val clean = trim().replace(" ", "").replace("\n", "")
    if (clean.length % 2 != 0 || clean.isEmpty()) return null
    return try {
        ByteArray(clean.length / 2) { i ->
            clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
    } catch (_: Exception) {
        null
    }
}
