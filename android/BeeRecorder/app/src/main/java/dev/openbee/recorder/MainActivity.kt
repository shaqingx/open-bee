package dev.openbee.recorder

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import dev.openbee.recorder.audio.AudioPreviewPlayer
import dev.openbee.recorder.ble.BeeBLEManager
import dev.openbee.recorder.ble.BeeRecorderService
import dev.openbee.recorder.ui.BeeTheme
import dev.openbee.recorder.ui.MainScreen

class MainActivity : ComponentActivity() {

    private lateinit var ble: BeeBLEManager
    private lateinit var player: AudioPreviewPlayer

    private val permissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { results ->
        if (hasBlePermissions()) {
            BeeRecorderService.start(this)
            ble.startIfBonded()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        ble = BeeBLEManager.getInstance(applicationContext)
        player = AudioPreviewPlayer(applicationContext)

        requestNeededPermissions()

        setContent {
            BeeTheme {
                MainScreen(ble = ble, player = player)
            }
        }
    }

    override fun onResume() {
        super.onResume()
        if (hasBlePermissions()) {
            BeeRecorderService.start(this)
            ble.onAppBecameActive()
        }
    }

    override fun onDestroy() {
        player.stop()
        super.onDestroy()
    }

    private fun requiredPermissions(): Array<String> {
        val list = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            list.add(Manifest.permission.BLUETOOTH_SCAN)
            list.add(Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            list.add(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            list.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        return list.toTypedArray()
    }

    private fun hasBlePermissions(): Boolean {
        val blePerms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return blePerms.all {
            ContextCompat.checkSelfPermission(this, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestNeededPermissions() {
        val missing = requiredPermissions().filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            BeeRecorderService.start(this)
        } else {
            permissionLauncher.launch(missing.toTypedArray())
        }
    }
}
