package dev.openbee.recorder.ui

import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import android.app.TimePickerDialog
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.BatterySaver
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.FileOpen
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.rounded.BluetoothSearching
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import dev.openbee.recorder.ble.BeeBLEManager
import dev.openbee.recorder.ble.BeeButtonAction
import dev.openbee.recorder.ble.BeeUiState
import dev.openbee.recorder.sync.MacSyncStatus
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.roundToInt

private enum class SettingsPage(val title: String) {
    ROOT("设置"),
    MAC_REMOTE_HOST("远程备用地址"),
    RECORD_SCHEDULE("录音计划"),
    BUTTONS("按键交互"),
    DEVICE_HARDWARE("硬件与连接"),
    DEVICE_SECRETS("设备密钥"),
    MEETINGS("会议记录"),
    BOOKMARKS("重点标记"),
    TRASH("回收站"),
    LOGS("运行日志")
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsSheet(ble: BeeBLEManager, onDismiss: () -> Unit) {
    val palette = LocalBeePalette.current
    val state by ble.uiState.collectAsState()
    val logs by ble.logs.collectAsState()
    val context = LocalContext.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var page by remember { mutableStateOf(SettingsPage.ROOT) }
    var showEmptyTrashConfirm by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        ble.queryLedBrightness()
        ble.queryAudioBitrate()
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.groupedBackground,
        dragHandle = null
    ) {
        Scaffold(
            containerColor = palette.groupedBackground,
            topBar = {
                CenterAlignedTopAppBar(
                    title = {
                        Text(page.title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                    },
                    navigationIcon = {
                        if (page != SettingsPage.ROOT) {
                            IconButton(onClick = {
                                page = if (page == SettingsPage.DEVICE_SECRETS) {
                                    SettingsPage.DEVICE_HARDWARE
                                } else {
                                    SettingsPage.ROOT
                                }
                            }) {
                                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回", tint = palette.textPrimary)
                            }
                        }
                    },
                    actions = {
                        when (page) {
                            SettingsPage.ROOT -> TextButton(onClick = onDismiss) {
                                Text("完成", color = palette.textPrimary, fontWeight = FontWeight.SemiBold)
                            }
                            SettingsPage.LOGS -> IconButton(onClick = { shareFile(context, ble.eventLogFile, "text/plain") }) {
                                Icon(Icons.Default.Share, contentDescription = "导出日志", tint = palette.textPrimary)
                            }
                            SettingsPage.TRASH -> if (state.trashedSegments.isNotEmpty()) {
                                TextButton(onClick = { showEmptyTrashConfirm = true }) {
                                    Text("清空", color = palette.recordAccent, fontWeight = FontWeight.SemiBold)
                                }
                            }
                            else -> Unit
                        }
                    },
                    colors = TopAppBarDefaults.centerAlignedTopAppBarColors(containerColor = palette.groupedBackground)
                )
            }
        ) { innerPad ->
            Box(modifier = Modifier.fillMaxSize().padding(innerPad)) {
                when (page) {
                    SettingsPage.ROOT -> SettingsRootPage(
                        ble = ble,
                        state = state,
                        logsCount = logs.size,
                        onNavigate = { page = it }
                    )
                    SettingsPage.MAC_REMOTE_HOST -> MacRemoteHostSubpage(ble = ble, state = state)
                    SettingsPage.RECORD_SCHEDULE -> RecordScheduleSubpage(ble = ble, state = state)
                    SettingsPage.BUTTONS -> ButtonsSubpage(ble = ble, state = state)
                    SettingsPage.DEVICE_HARDWARE -> DeviceHardwareSubpage(
                        ble = ble,
                        state = state,
                        onOpenSecrets = { page = SettingsPage.DEVICE_SECRETS },
                        onClose = onDismiss
                    )
                    SettingsPage.DEVICE_SECRETS -> DeviceSecretsSubpage(ble = ble, state = state, onImported = null)
                    SettingsPage.MEETINGS -> MeetingsSubpage(ble = ble, state = state)
                    SettingsPage.BOOKMARKS -> BookmarksSubpage(ble = ble, state = state)
                    SettingsPage.TRASH -> TrashSubpage(ble = ble, state = state)
                    SettingsPage.LOGS -> LogsSubpage(ble = ble, state = state)
                }
            }
        }
    }

    if (showEmptyTrashConfirm) {
        AlertDialog(
            onDismissRequest = { showEmptyTrashConfirm = false },
            title = { Text("清空回收站？") },
            text = { Text("将永久删除回收站中的 ${state.trashedSegments.size} 段录音，操作不可撤销。") },
            confirmButton = {
                TextButton(onClick = {
                    ble.emptyTrash()
                    showEmptyTrashConfirm = false
                }) { Text("全部永久删除", color = palette.recordAccent) }
            },
            dismissButton = {
                TextButton(onClick = { showEmptyTrashConfirm = false }) { Text("取消") }
            }
        )
    }
}

// MARK: - Root Settings (Clean 4-Object Mental Model + Diagnostics)

@Composable
private fun SettingsRootPage(
    ble: BeeBLEManager,
    state: BeeUiState,
    logsCount: Int,
    onNavigate: (SettingsPage) -> Unit
) {
    val palette = LocalBeePalette.current
    val scheduleSummary = remember(
        state.recordScheduleEnabled,
        state.recordScheduleWeekdays,
        state.recordScheduleStartMinute,
        state.recordScheduleEndMinute
    ) {
        if (!state.recordScheduleEnabled) {
            "关闭"
        } else if (state.recordScheduleWeekdays.isEmpty()) {
            "未选录音日"
        } else {
            val days = BeeBLEManager.formatRecordWeekdaysSummary(state.recordScheduleWeekdays)
            val range = BeeBLEManager.formatRecordTimeRange(
                state.recordScheduleStartMinute,
                state.recordScheduleEndMinute
            )
            "$days $range"
        }
    }
    val deviceHardwareSummary = remember(state.ledBrightness, state.batteryPercent) {
        buildList {
            state.ledBrightness?.let { add(if (it == 0) "关灯" else "灯 $it%") }
            state.batteryPercent?.let { add("$it%") }
        }.joinToString(" · ")
    }
    val remoteHostSummary = remember(state.macManualHost) {
        val trimmed = state.macManualHost.trim()
        if (trimmed.isEmpty()) "未设置" else trimmed
    }
    val bitrateOptions = listOf(16000, 24000, 32000, 48000, 64000).map { bps ->
        bps to when (bps) {
            16000 -> "16 kbps（省电）"
            24000 -> "24 kbps（均衡）"
            32000 -> "32 kbps（标准）"
            48000 -> "48 kbps（高清）"
            else -> "64 kbps（极清）"
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)
    ) {
        SettingsGroup(title = "同步到 Mac") {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 13.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("Mac 状态", fontSize = 15.sp, color = palette.textPrimary)
                Spacer(Modifier.weight(1f))
                if (state.macSyncStatus is MacSyncStatus.Syncing) {
                    CircularProgressIndicator(modifier = Modifier.size(13.dp), strokeWidth = 1.6.dp, color = palette.textSecondary)
                    Spacer(Modifier.width(6.dp))
                } else if (state.macSyncStatus.isOnlineOrSyncing) {
                    Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(palette.liveGreen))
                    Spacer(Modifier.width(6.dp))
                }
                Text(state.macSyncStatus.summaryText, fontSize = 12.sp, color = palette.textSecondary)
            }
            GroupDivider()
            NavRow("远程备用地址", remoteHostSummary, compactValue = true) { onNavigate(SettingsPage.MAC_REMOTE_HOST) }
            GroupDivider()
            val syncFb = state.macManualSyncFeedback?.takeIf { !it.isMinutesTrigger && !state.macSyncStatus.isSyncingNow }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable(enabled = !state.macSyncStatus.isSyncingNow) {
                        ble.syncToMacNow("手动同步", isManual = true)
                    }
                    .padding(horizontal = 14.dp, vertical = 13.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                if (state.macSyncStatus is MacSyncStatus.Syncing) {
                    CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 1.6.dp, color = palette.textSecondary)
                    Spacer(Modifier.width(8.dp))
                }
                val syncLabel = when (val st = state.macSyncStatus) {
                    is MacSyncStatus.Syncing -> if (st.total > 0) "正在同步 (${st.completed}/${st.total})…" else "正在核对 Mac…"
                    else -> "立即同步到 Mac"
                }
                Text(
                    text = syncLabel,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.Medium,
                    color = if (state.macSyncStatus.isSyncingNow) palette.textSecondary else palette.textPrimary
                )
                Spacer(Modifier.weight(1f))
                if (syncFb != null) {
                    Text(
                        text = syncFb.text,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = when {
                            syncFb.isFailure -> palette.markAccent
                            syncFb.didUpload -> palette.liveGreen
                            else -> palette.textSecondary
                        }
                    )
                }
            }
        }

        SettingsGroup(title = "录音") {
            NavRow("录音计划", scheduleSummary) { onNavigate(SettingsPage.RECORD_SCHEDULE) }
            GroupDivider()
            val curBps = state.audioBitrate ?: 32000
            PickerRow(
                label = "录音码率",
                selectedLabel = bitrateOptions.firstOrNull { it.first == curBps }?.second ?: "${curBps / 1000} kbps",
                options = bitrateOptions,
                onSelect = { ble.setAudioBitrate(it) }
            )
        }

        SettingsGroup(title = "Bee 手环") {
            NavRow("按键交互", state.doublePressAction.title.substringBefore("（")) { onNavigate(SettingsPage.BUTTONS) }
            GroupDivider()
            NavRow("硬件与连接", deviceHardwareSummary) { onNavigate(SettingsPage.DEVICE_HARDWARE) }
        }

        SettingsGroup(title = "数据") {
            NavRow("会议记录", "${state.meetings.size} 场") { onNavigate(SettingsPage.MEETINGS) }
            GroupDivider()
            NavRow("重点标记", "${state.bookmarks.size} 条") { onNavigate(SettingsPage.BOOKMARKS) }
            GroupDivider()
            NavRow("回收站", "${state.trashedSegments.size} 段") { onNavigate(SettingsPage.TRASH) }
        }

        SettingsGroup(title = null) {
            NavRow("运行日志", "$logsCount 条") { onNavigate(SettingsPage.LOGS) }
        }

        Spacer(Modifier.height(24.dp))
    }
}

// MARK: - Subpages

@Composable
private fun MacRemoteHostSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    var hostDraft by remember(state.macManualHost) { mutableStateOf(state.macManualHost) }

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)
    ) {
        SettingsGroup(title = "Mac 远程备用地址", footer = "同局域网优先 mDNS 直连 Mac；外出 5G 自动走此处 Tailscale 备用地址回传。") {
            OutlinedTextField(
                value = hostDraft,
                onValueChange = {
                    hostDraft = it
                    ble.setMacManualHost(it)
                },
                placeholder = { Text("例如 100.x.x.x:18820", fontSize = 13.sp) },
                singleLine = true,
                textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 13.sp, color = palette.textPrimary),
                modifier = Modifier.fillMaxWidth().padding(12.dp)
            )
        }
    }
}

@Composable
private fun RecordScheduleSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)
    ) {
        SettingsGroup(
            title = null,
            footer = if (state.recordScheduleEnabled) {
                "仅在计划内自动录音，其余时间自动硬件休眠（不录音、不传流）；休眠期间手动开始录音当段不打断，会议中不打断。"
            } else {
                "关闭时不限制时段，全天按手动开关状态录音；开启后可在非工作时段自动休眠省电。"
            }
        ) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("按计划自动录音", fontSize = 15.sp, color = palette.textPrimary, modifier = Modifier.weight(1f))
                Switch(
                    checked = state.recordScheduleEnabled,
                    onCheckedChange = { ble.setRecordScheduleEnabled(it) }
                )
            }
            if (state.recordScheduleEnabled) {
                GroupDivider()
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("录音日", fontSize = 15.sp, color = palette.textPrimary)
                        Spacer(Modifier.weight(1f))
                        Text(
                            text = BeeBLEManager.formatRecordWeekdaysSummary(state.recordScheduleWeekdays),
                            fontSize = 13.sp,
                            color = palette.textSecondary
                        )
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        for (day in 1..7) {
                            val isSelected = state.recordScheduleWeekdays.contains(day)
                            val shortName = BeeBLEManager.weekdayShortName(day)
                            Surface(
                                shape = CircleShape,
                                color = if (isSelected) palette.textPrimary else palette.pillBackground,
                                border = if (isSelected) null else BorderStroke(0.5.dp, palette.hairline),
                                modifier = Modifier
                                    .size(36.dp)
                                    .clip(CircleShape)
                                    .semantics {
                                        contentDescription = "周$shortName，${if (isSelected) "录音" else "休眠"}"
                                        selected = isSelected
                                    }
                                    .clickable {
                                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        ble.toggleRecordScheduleWeekday(day)
                                    }
                            ) {
                                Box(contentAlignment = Alignment.Center) {
                                    Text(
                                        text = shortName,
                                        fontSize = 14.sp,
                                        fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                                        color = if (isSelected) palette.cardBackground else palette.textSecondary
                                    )
                                }
                            }
                        }
                    }
                }
                GroupDivider()
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Text("录音时段", fontSize = 15.sp, color = palette.textPrimary)
                        Spacer(Modifier.weight(1f))
                        Surface(
                            shape = RoundedCornerShape(8.dp),
                            color = palette.pillBackground,
                            border = BorderStroke(0.5.dp, palette.hairline),
                            modifier = Modifier
                                .clip(RoundedCornerShape(8.dp))
                                .clickable {
                                    TimePickerDialog(
                                        context,
                                        { _, h, m -> ble.setRecordScheduleTime(h * 60 + m, state.recordScheduleEndMinute) },
                                        state.recordScheduleStartMinute / 60,
                                        state.recordScheduleStartMinute % 60,
                                        true
                                    ).show()
                                }
                        ) {
                            Text(
                                text = BeeBLEManager.formatMinuteOfDay(state.recordScheduleStartMinute),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.textPrimary,
                                style = TextStyle(fontFeatureSettings = "tnum"),
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                        }
                        Text(
                            text = if (state.recordScheduleStartMinute > state.recordScheduleEndMinute && state.recordScheduleEndMinute > 0) "至 次日" else "至",
                            fontSize = 13.sp,
                            color = palette.textSecondary
                        )
                        Surface(
                            shape = RoundedCornerShape(8.dp),
                            color = palette.pillBackground,
                            border = BorderStroke(0.5.dp, palette.hairline),
                            modifier = Modifier
                                .clip(RoundedCornerShape(8.dp))
                                .clickable {
                                    TimePickerDialog(
                                        context,
                                        { _, h, m -> ble.setRecordScheduleTime(state.recordScheduleStartMinute, h * 60 + m) },
                                        state.recordScheduleEndMinute / 60,
                                        state.recordScheduleEndMinute % 60,
                                        true
                                    ).show()
                                }
                        ) {
                            Text(
                                text = BeeBLEManager.formatMinuteOfDay(state.recordScheduleEndMinute),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.textPrimary,
                                style = TextStyle(fontFeatureSettings = "tnum"),
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                        }
                    }
                    if (state.recordScheduleStartMinute == state.recordScheduleEndMinute) {
                        Text(
                            text = "起止相同时，选中的录音日全天 24 小时录音",
                            fontSize = 12.sp,
                            color = palette.textSecondary
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ButtonsSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        SettingsGroup(title = null, footer = "长按可录制独立语音备忘；按键切换会议自带 3 秒防误触与状态通知回执。") {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("单击开始 / 停止录音", fontSize = 15.sp, color = palette.textPrimary, modifier = Modifier.weight(1f))
                Switch(
                    checked = state.singlePressMuteEnabled,
                    onCheckedChange = { ble.setSinglePressMuteEnabled(it) }
                )
            }
            GroupDivider()
            PickerRow(
                label = "双击",
                selectedLabel = state.doublePressAction.title,
                options = BeeButtonAction.doublePressOptions.map { it to it.title },
                onSelect = { ble.setDoublePressAction(it) }
            )
            GroupDivider()
            PickerRow(
                label = "长按",
                selectedLabel = state.holdAction.title,
                options = BeeButtonAction.holdOptions.map { it to it.title },
                onSelect = { ble.setHoldAction(it) }
            )
        }
    }
}

@Composable
private fun DeviceHardwareSubpage(
    ble: BeeBLEManager,
    state: BeeUiState,
    onOpenSecrets: () -> Unit,
    onClose: () -> Unit
) {
    val palette = LocalBeePalette.current
    val context = LocalContext.current
    var brightnessDraft by remember(state.ledBrightness) { mutableFloatStateOf((state.ledBrightness ?: 50).toFloat()) }
    var isDragging by remember { mutableStateOf(false) }
    var showForgetAlert by remember { mutableStateOf(false) }

    val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
    var isIgnoringBatteryOpt by remember { mutableStateOf(pm?.isIgnoringBatteryOptimizations(context.packageName) == true) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        isIgnoringBatteryOpt = pm?.isIgnoringBatteryOptimizations(context.packageName) == true
    }

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)
    ) {
        SettingsGroup(title = "指示灯") {
            Column(modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
                Row(modifier = Modifier.fillMaxWidth()) {
                    Text("录音中指示灯亮度", fontSize = 15.sp, color = palette.textPrimary)
                    Spacer(Modifier.weight(1f))
                    val pct = brightnessDraft.roundToInt()
                    Text(
                        text = if (state.ledBrightness != null || isDragging) (if (pct == 0) "0%（关闭）" else "$pct%") else "—",
                        fontSize = 13.sp,
                        color = palette.textSecondary,
                        style = TextStyle(fontFeatureSettings = "tnum")
                    )
                }
                Slider(
                    value = brightnessDraft,
                    onValueChange = {
                        isDragging = true
                        brightnessDraft = it
                        ble.setLedBrightness(it.roundToInt(), immediate = false)
                    },
                    onValueChangeFinished = {
                        isDragging = false
                        ble.setLedBrightness(brightnessDraft.roundToInt(), immediate = true)
                    },
                    valueRange = 0f..100f
                )
            }
        }

        SettingsGroup(title = "蓝牙连接") {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("自动重连", fontSize = 15.sp, color = palette.textPrimary, modifier = Modifier.weight(1f))
                Switch(
                    checked = state.autoReconnect,
                    onCheckedChange = { if (it != state.autoReconnect) ble.toggleAutoReconnect() }
                )
            }
            GroupDivider()
            val alertOpts = listOf(1 to "1 分钟", 3 to "3 分钟", 5 to "5 分钟", 0 to "关闭")
            PickerRow(
                label = "断连提醒",
                selectedLabel = alertOpts.firstOrNull { it.first == state.disconnectAlertMinutes }?.second ?: "${state.disconnectAlertMinutes} 分钟",
                options = alertOpts,
                onSelect = { ble.setDisconnectAlertMinutes(it) }
            )
            GroupDivider()
            ActionRow(
                icon = Icons.Default.BatterySaver,
                label = if (isIgnoringBatteryOpt) "后台保活：已允许无限制运行" else "允许后台无限制运行（部分机型建议开启）",
                tint = if (isIgnoringBatteryOpt) palette.liveGreen else palette.textPrimary
            ) {
                try {
                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                        data = Uri.parse("package:${context.packageName}")
                    }
                    context.startActivity(intent)
                } catch (_: Exception) {
                    context.startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                }
            }
        }

        SettingsGroup(title = "设备信息") {
            NavRow("设备密钥", if (state.secretsLoaded) state.deviceIdText else "未导入") {
                onOpenSecrets()
            }
            GroupDivider()
            val mvStr = state.batteryMillivolts?.let { " · ${it}mV" } ?: ""
            val chgStr = if (state.isCharging) " · 充电中" else ""
            InfoRow("电池详情", (state.batteryPercent?.let { "$it%" } ?: "—") + mvStr + chgStr, mono = true)
            GroupDivider()
            ActionRow(icon = Icons.Default.Favorite, label = "刷新设备状态", tint = palette.textPrimary) {
                ble.probeNow()
                onClose()
            }
        }

        SettingsGroup(title = "配对管理") {
            ActionRow(icon = Icons.Rounded.BluetoothSearching, label = "绑定新设备", tint = palette.textPrimary) {
                ble.startScanAndPair()
                onClose()
            }
            GroupDivider()
            ActionRow(icon = Icons.Default.Delete, label = "解除绑定", tint = palette.recordAccent) {
                showForgetAlert = true
            }
        }
        Spacer(Modifier.height(24.dp))
    }

    if (showForgetAlert) {
        AlertDialog(
            onDismissRequest = { showForgetAlert = false },
            title = { Text("清除本地设备绑定？") },
            text = { Text("不会删除已保存的录音文件。如需重新配对，请同时在系统「设置 → 蓝牙」中取消配对 Bee。") },
            confirmButton = {
                TextButton(onClick = {
                    ble.forgetSavedDevice()
                    showForgetAlert = false
                    onClose()
                }) { Text("清除", color = palette.recordAccent) }
            },
            dismissButton = {
                TextButton(onClick = { showForgetAlert = false }) { Text("取消") }
            }
        )
    }
}

@Composable
private fun MeetingsSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    if (state.meetings.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.padding(horizontal = 32.dp)
            ) {
                Icon(Icons.Default.Groups, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(32.dp))
                Text("暂无会议标记", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                Text("开会前在主页点「开始会议」，结束后点「结束会议」。同步到 Mac 后会自动合段并生成纪要。", fontSize = 13.sp, color = palette.textSecondary)
            }
        }
        return
    }

    LazyColumn(
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(state.meetings.reversed(), key = { it.id }) { mtg ->
            val pauseTxt = if (mtg.pauseCount > 0) " · 含 ${mtg.pauseCount} 次暂停" else ""
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = palette.cardBackground,
                border = BorderStroke(0.5.dp, palette.hairline)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Text(
                            text = "${DayDateHelper.shortLabel(mtg.dateFolder)} · ${mtg.formattedStartTime} – ${mtg.formattedEndTime}",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.textPrimary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                        Text(
                            text = "有效时长 ${mtg.formattedDuration}$pauseTxt",
                            fontSize = 12.sp,
                            color = palette.textSecondary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                    }
                    IconButton(onClick = { ble.deleteMeeting(mtg.id) }) {
                        Icon(Icons.Default.Delete, contentDescription = "删除", tint = palette.recordAccent, modifier = Modifier.size(18.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun BookmarksSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    if (state.bookmarks.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Default.Bookmark, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(32.dp))
                Text("暂无重点标记", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                Text("录音时点「标重点」或双击机身即可记录时间戳。", fontSize = 13.sp, color = palette.textSecondary)
            }
        }
        return
    }

    val fmt = remember { SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US) }
    LazyColumn(
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(state.bookmarks.reversed(), key = { it.epochMs }) { bm ->
            val srcLabel = when (bm.source) {
                "manual_button" -> "手动标记"
                "double_press" -> "双击机身"
                "hold" -> "长按机身"
                else -> bm.source
            }
            Surface(shape = RoundedCornerShape(14.dp), color = palette.cardBackground) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            text = fmt.format(Date(bm.epochMs)),
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.textPrimary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                        Text(
                            text = srcLabel + if (bm.activeFile != null) " · 已关联录音" else " · 无关联录音",
                            fontSize = 12.sp,
                            color = palette.textSecondary
                        )
                    }
                    IconButton(onClick = { ble.deleteBookmark(bm.epochMs) }) {
                        Icon(Icons.Default.Delete, contentDescription = "删除", tint = palette.recordAccent, modifier = Modifier.size(18.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun TrashSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    if (state.trashedSegments.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Default.Delete, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(32.dp))
                Text("回收站为空", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                Text("在列表左滑删除的录音会在这里保留 30 天，期间可随时恢复。", fontSize = 13.sp, color = palette.textSecondary)
            }
        }
        return
    }

    LazyColumn(
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(state.trashedSegments, key = { it.id }) { item ->
            Surface(shape = RoundedCornerShape(14.dp), color = palette.cardBackground) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = "${DayDateHelper.shortLabel(item.dateFolder)} · ${item.formattedTimeOfDay}",
                                fontSize = 14.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.textPrimary,
                                style = TextStyle(fontFeatureSettings = "tnum")
                            )
                            if (item.isVoiceMemo) {
                                Surface(shape = CircleShape, color = palette.pillBackground) {
                                    Text("备忘", fontSize = 10.sp, color = palette.textSecondary, modifier = Modifier.padding(horizontal = 6.dp, vertical = 1.dp))
                                }
                            }
                        }
                        Text(
                            text = "${item.formattedDuration} · ${item.formattedSize} · 还剩 ${item.daysRemaining} 天",
                            fontSize = 12.sp,
                            color = palette.textSecondary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                    }
                    Surface(
                        shape = CircleShape,
                        color = palette.pillBackground,
                        modifier = Modifier.clip(CircleShape).clickable { ble.restoreTrashedSegment(item) }
                    ) {
                        Text(
                            text = "恢复",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.textPrimary,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                        )
                    }
                    IconButton(onClick = { ble.permanentlyDeleteTrashed(item) }) {
                        Icon(Icons.Default.Delete, contentDescription = "彻底删除", tint = palette.recordAccent, modifier = Modifier.size(18.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun LogsSubpage(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    val t by ble.telemetry.collectAsState()
    val logs by ble.logs.collectAsState()

    LazyColumn(
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        item {
            SettingsGroup(title = "运行指标") {
                InfoRow("硬件状态", state.deviceStateText)
                GroupDivider()
                InfoRow("当前文件", t.activeSegmentName, mono = true)
                GroupDivider()
                InfoRow("人声检测", if (t.isNeuralVadLoaded) "Silero VAD ONNX" else "能量门限兜底")
                GroupDivider()
                InfoRow("已收 AAC 帧", "${t.totalFrames}", mono = true)
                GroupDivider()
                InfoRow("断连 · 自愈", "${state.disconnectCount} · ${state.watchdogRecoveryCount}", mono = true)
            }
        }
        item {
            Text(
                text = "事件时间线",
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = palette.textSecondary,
                modifier = Modifier.padding(start = 4.dp, top = 4.dp)
            )
        }
        items(logs, key = { it.id }) { entry ->
            val lvlColor = when (entry.level) {
                "ERR" -> palette.recordAccent
                "WARN", "DISC", "WATCHDOG", "ALERT" -> palette.markAccent
                "AUTH", "AUDIO", "BAT", "SYNC" -> palette.liveGreen
                "MEMO", "MEET" -> palette.memoAccent
                else -> palette.textSecondary
            }
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 2.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(entry.formattedTime, fontSize = 11.sp, fontFamily = FontFamily.Monospace, color = palette.textTertiary)
                Text(entry.level.padEnd(5), fontSize = 11.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold, color = lvlColor)
                Text(entry.message, fontSize = 11.sp, color = palette.textPrimary, modifier = Modifier.weight(1f))
            }
        }
    }
}

// MARK: - Reusable Clean Settings Components

@Composable
private fun SettingsGroup(
    title: String?,
    footer: String? = null,
    content: @Composable () -> Unit
) {
    val palette = LocalBeePalette.current
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (!title.isNullOrEmpty()) {
            Text(
                text = title,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = palette.textSecondary,
                modifier = Modifier.padding(start = 12.dp)
            )
        }
        Surface(
            shape = RoundedCornerShape(14.dp),
            color = palette.cardBackground,
            border = BorderStroke(0.5.dp, palette.hairline),
            modifier = Modifier.fillMaxWidth()
        ) {
            Column { content() }
        }
        if (!footer.isNullOrEmpty()) {
            Text(
                text = footer,
                fontSize = 12.sp,
                color = palette.textTertiary,
                modifier = Modifier.padding(horizontal = 12.dp)
            )
        }
    }
}

@Composable
private fun GroupDivider() {
    HorizontalDivider(modifier = Modifier.padding(start = 14.dp), thickness = 0.5.dp, color = LocalBeePalette.current.hairline)
}

@Composable
private fun NavRow(label: String, value: String, compactValue: Boolean = false, onClick: () -> Unit) {
    val palette = LocalBeePalette.current
    Row(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 14.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, fontSize = 15.sp, color = palette.textPrimary, maxLines = 1)
        if (value.isNotEmpty()) {
            Spacer(Modifier.width(12.dp))
            Text(
                text = value,
                fontSize = if (compactValue) 12.sp else 14.sp,
                fontFamily = if (compactValue) FontFamily.Monospace else FontFamily.Default,
                color = palette.textSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                textAlign = TextAlign.End,
                style = TextStyle(fontFeatureSettings = "tnum"),
                modifier = Modifier.weight(1f)
            )
            Spacer(Modifier.width(4.dp))
        } else {
            Spacer(Modifier.weight(1f))
        }
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(18.dp))
    }
}

@Composable
private fun InfoRow(label: String, value: String, mono: Boolean = false) {
    val palette = LocalBeePalette.current
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, fontSize = 14.sp, color = palette.textPrimary)
        Spacer(Modifier.weight(1f))
        Text(
            text = value,
            fontSize = 12.sp,
            fontFamily = if (mono) FontFamily.Monospace else FontFamily.Default,
            color = palette.textSecondary
        )
    }
}

@Composable
private fun ActionRow(icon: ImageVector, label: String, tint: Color, onClick: () -> Unit) {
    Row(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 14.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(18.dp))
        Spacer(Modifier.width(10.dp))
        Text(label, fontSize = 15.sp, color = tint)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DeviceSecretsImportSheet(ble: BeeBLEManager, onDismiss: () -> Unit) {
    val palette = LocalBeePalette.current
    val state by ble.uiState.collectAsState()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.groupedBackground,
        dragHandle = null
    ) {
        Scaffold(
            containerColor = palette.groupedBackground,
            topBar = {
                CenterAlignedTopAppBar(
                    title = {
                        Text("导入设备密钥", fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                    },
                    actions = {
                        TextButton(onClick = onDismiss) {
                            Text("完成", color = palette.textPrimary, fontWeight = FontWeight.SemiBold)
                        }
                    },
                    colors = TopAppBarDefaults.centerAlignedTopAppBarColors(containerColor = palette.groupedBackground)
                )
            }
        ) { innerPad ->
            Box(modifier = Modifier.fillMaxSize().padding(innerPad)) {
                DeviceSecretsSubpage(
                    ble = ble,
                    state = state,
                    onImported = onDismiss
                )
            }
        }
    }
}

@Composable
private fun DeviceSecretsSubpage(
    ble: BeeBLEManager,
    state: BeeUiState,
    onImported: (() -> Unit)?
) {
    val palette = LocalBeePalette.current
    val context = LocalContext.current
    var jsonDraft by remember { mutableStateOf("") }
    var errorMessage by remember { mutableStateOf<String?>(null) }
    var successMessage by remember { mutableStateOf<String?>(null) }
    var showClearConfirm by remember { mutableStateOf(false) }

    fun handleImport(rawText: String) {
        ble.importSecrets(rawText)
            .onSuccess { parsed ->
                jsonDraft = ""
                errorMessage = null
                successMessage = "已保存密钥（设备 ID：${parsed.deviceIdHex}）"
                onImported?.invoke()
            }
            .onFailure { err ->
                successMessage = null
                errorMessage = err.message ?: "密钥校验失败，请检查 JSON 格式。"
            }
    }

    val filePicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenDocument()
    ) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        runCatching {
            context.contentResolver.openInputStream(uri)?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
                ?: error("无法读取所选文件")
        }.onSuccess { content ->
            handleImport(content)
        }.onFailure { err ->
            successMessage = null
            errorMessage = "读取文件失败：${err.localizedMessage ?: "未知错误"}"
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp)
    ) {
        SettingsGroup(
            title = "当前状态",
            footer = "使用 scripts/extract_secrets.py 从手环配对日志中提取 device_secrets.json 后导入。密钥仅保存在本机，不会上传到任何第三方服务器。"
        ) {
            InfoRow("加载状态", if (state.secretsLoaded) "已加载" else "未导入")
            if (state.secretsLoaded) {
                GroupDivider()
                InfoRow("设备 ID", state.deviceIdText, mono = true)
            }
        }

        SettingsGroup(title = "导入密钥") {
            ActionRow(icon = Icons.Default.FileOpen, label = "选择 device_secrets.json 文件", tint = palette.textPrimary) {
                errorMessage = null
                successMessage = null
                filePicker.launch(arrayOf("application/json", "text/plain", "*/*"))
            }
            GroupDivider()
            ActionRow(icon = Icons.Default.ContentPaste, label = "从剪贴板粘贴 JSON", tint = palette.textPrimary) {
                errorMessage = null
                successMessage = null
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                val clipText = cm?.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()?.trim().orEmpty()
                if (clipText.isNotEmpty()) {
                    jsonDraft = clipText
                } else {
                    errorMessage = "剪贴板为空。"
                }
            }
            GroupDivider()
            Column(
                modifier = Modifier.fillMaxWidth().padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                OutlinedTextField(
                    value = jsonDraft,
                    onValueChange = { jsonDraft = it },
                    placeholder = { Text("{\"device_id_hex\": ..., \"sealed_token_hex\": ..., \"aes_ctr_key_hex\": ...}", fontSize = 12.sp) },
                    minLines = 5,
                    maxLines = 8,
                    textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 12.sp, color = palette.textPrimary),
                    modifier = Modifier.fillMaxWidth()
                )
                Surface(
                    shape = CircleShape,
                    color = if (jsonDraft.isNotBlank()) palette.textPrimary else palette.pillBackground,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(40.dp)
                        .clip(CircleShape)
                        .clickable(enabled = jsonDraft.isNotBlank()) {
                            handleImport(jsonDraft)
                        }
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Text(
                            text = "校验并保存",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = if (jsonDraft.isNotBlank()) palette.groupedBackground else palette.textTertiary
                        )
                    }
                }
                if (errorMessage != null) {
                    Text(errorMessage!!, fontSize = 12.sp, color = palette.recordAccent)
                }
                if (successMessage != null) {
                    Text(successMessage!!, fontSize = 12.sp, color = palette.liveGreen)
                }
            }
        }

        if (state.secretsLoaded) {
            SettingsGroup(title = null) {
                ActionRow(icon = Icons.Default.Delete, label = "清除本地密钥", tint = palette.recordAccent) {
                    showClearConfirm = true
                }
            }
        }
        Spacer(Modifier.height(24.dp))
    }

    if (showClearConfirm) {
        AlertDialog(
            onDismissRequest = { showClearConfirm = false },
            title = { Text("清除本地设备密钥？") },
            text = { Text("清除后将无法解密手环音频流，也无法与电脑端局域网同步，需要重新导入。") },
            confirmButton = {
                TextButton(onClick = {
                    ble.clearImportedSecrets()
                    successMessage = null
                    errorMessage = null
                    showClearConfirm = false
                }) { Text("清除", color = palette.recordAccent) }
            },
            dismissButton = {
                TextButton(onClick = { showClearConfirm = false }) { Text("取消") }
            }
        )
    }
}

@Composable
private fun <T> PickerRow(
    label: String,
    selectedLabel: String,
    options: List<Pair<T, String>>,
    onSelect: (T) -> Unit
) {
    val palette = LocalBeePalette.current
    var expanded by remember { mutableStateOf(false) }
    Box {
        Row(
            modifier = Modifier.fillMaxWidth().clickable { expanded = true }.padding(horizontal = 14.dp, vertical = 13.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(label, fontSize = 15.sp, color = palette.textPrimary)
            Spacer(Modifier.weight(1f))
            Text(selectedLabel, fontSize = 14.sp, color = palette.textSecondary)
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            options.forEach { (value, title) ->
                DropdownMenuItem(
                    text = { Text(title) },
                    trailingIcon = if (title == selectedLabel) {
                        { Icon(Icons.Rounded.Check, contentDescription = null, modifier = Modifier.size(16.dp)) }
                    } else null,
                    onClick = {
                        expanded = false
                        onSelect(value)
                    }
                )
            }
        }
    }
}
