package dev.openbee.recorder.ui

import android.content.Context
import android.content.Intent
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BatteryChargingFull
import androidx.compose.material.icons.filled.BatteryFull
import androidx.compose.material.icons.filled.BatteryStd
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentCut
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.CalendarToday
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.rounded.BluetoothSearching
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.UnfoldMore
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import androidx.core.content.FileProvider
import dev.openbee.recorder.audio.ActiveMeetingDraft
import dev.openbee.recorder.audio.AdtsDurationCalculator
import dev.openbee.recorder.audio.AudioPreviewPlayer
import dev.openbee.recorder.audio.AudioWaveformCache
import dev.openbee.recorder.audio.BeeBookmark
import dev.openbee.recorder.audio.BeeMeeting
import dev.openbee.recorder.audio.BeeMeetingSegment
import dev.openbee.recorder.audio.RecordedSegment
import dev.openbee.recorder.ble.BeeBLEManager
import dev.openbee.recorder.ble.BeeTelemetryState
import dev.openbee.recorder.ble.BeeUiState
import dev.openbee.recorder.ble.ConnectionPhase
import dev.openbee.recorder.ble.SegmentBookmarkMarker
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private const val DAY_SECONDS = 86_400.0

object DayDateHelper {
    fun todayKey(nowMs: Long = System.currentTimeMillis()): String =
        SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(nowMs))

    fun shortLabel(dateKey: String, nowMs: Long = System.currentTimeMillis()): String {
        val today = todayKey(nowMs)
        if (dateKey == today) return "今天"
        val cal = Calendar.getInstance().apply { timeInMillis = nowMs; add(Calendar.DAY_OF_YEAR, -1) }
        val yesterday = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(cal.time)
        if (dateKey == yesterday) return "昨天"
        val parsed = try { SimpleDateFormat("yyyy-MM-dd", Locale.US).parse(dateKey) } catch (_: Exception) { null } ?: return dateKey
        val nowCal = Calendar.getInstance().apply { timeInMillis = nowMs }
        val targetCal = Calendar.getInstance().apply { time = parsed }
        val m = targetCal.get(Calendar.MONTH) + 1
        val d = targetCal.get(Calendar.DAY_OF_MONTH)
        return if (nowCal.get(Calendar.YEAR) == targetCal.get(Calendar.YEAR)) "${m}月${d}日"
        else "${targetCal.get(Calendar.YEAR)}/$m/$d"
    }
}

fun shareFile(context: Context, file: File, mimeType: String = "audio/aac") {
    if (!file.exists()) return
    try {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, "分享 ${file.name}"))
    } catch (_: Exception) {}
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MainScreen(ble: BeeBLEManager, player: AudioPreviewPlayer) {
    val palette = LocalBeePalette.current
    val state by ble.uiState.collectAsState()
    val playingSeg by player.currentSegment.collectAsState()
    val playerError by player.errorMessage.collectAsState()
    var showSettings by remember { mutableStateOf(false) }

    LaunchedEffect(ble, player) {
        player.nextSegmentProvider = { finished -> ble.nextContiguousSegment(finished) }
    }

    Scaffold(
        containerColor = palette.groupedBackground,
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        topBar = {
            CenterAlignedTopAppBar(
                title = {
                    Text(
                        text = "Bee",
                        fontSize = 18.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.textPrimary
                    )
                },
                actions = {
                    IconButton(onClick = { showSettings = true }) {
                        Icon(
                            imageVector = Icons.Outlined.Settings,
                            contentDescription = "设置",
                            tint = palette.textPrimary
                        )
                    }
                },
                colors = TopAppBarDefaults.centerAlignedTopAppBarColors(
                    containerColor = palette.groupedBackground
                )
            )
        }
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
            contentAlignment = Alignment.TopCenter
        ) {
            // Responsive max-width so tablet and unfolded screens stay crisp and centered
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .widthIn(max = 680.dp)
            ) {
                HeroInstrumentCard(
                    ble = ble,
                    state = state,
                    modifier = Modifier.padding(
                        start = 16.dp,
                        end = 16.dp,
                        top = 4.dp,
                        bottom = 12.dp
                    )
                )

                RecordingsSection(
                    ble = ble,
                    state = state,
                    player = player,
                    bottomClearanceDp = if (playingSeg != null) 222 else 16,
                    modifier = Modifier.weight(1f)
                )
            }

            // Floating Audio Player overlay (zero layout impact on timeline rail!)
            AnimatedVisibility(
                visible = playingSeg != null,
                enter = slideInVertically(initialOffsetY = { it }) + fadeIn(),
                exit = slideOutVertically(targetOffsetY = { it }) + fadeOut(),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .widthIn(max = 680.dp)
                    .navigationBarsPadding()
                    .padding(horizontal = 12.dp, vertical = 8.dp)
            ) {
                val seg = playingSeg
                if (seg != null) {
                    val dur by player.duration.collectAsState()
                    val markers = remember(seg.fileName, state.bookmarks, dur) {
                        ble.bookmarkMarkers(seg, effectiveDuration = dur)
                    }
                    FloatingAudioPlayerCard(
                        player = player,
                        segment = seg,
                        markers = markers,
                        onDeleteMarker = { epochMs -> ble.deleteBookmark(epochMs) }
                    )
                }
            }
        }
    }

    if (showSettings) {
        SettingsSheet(ble = ble, onDismiss = { showSettings = false })
    }

    if (playerError != null) {
        AlertDialog(
            onDismissRequest = { player.clearError() },
            title = { Text("播放提示") },
            text = { Text(playerError ?: "") },
            confirmButton = {
                TextButton(onClick = { player.clearError() }) { Text("好的") }
            }
        )
    }
}

// MARK: - Compact Static Top Status Card (Zero Layout Shift, 1:1 iOS Parity)

@Composable
private fun HeroInstrumentCard(
    ble: BeeBLEManager,
    state: BeeUiState,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    val haptic = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    var bitrateMenuExpanded by remember { mutableStateOf(false) }
    var showSplitDone by remember { mutableStateOf(false) }

    val presetBitrates = listOf(16000, 24000, 32000, 48000, 64000)
    val bitrateOptions = remember(state.audioBitrate) {
        val cur = state.audioBitrate
        if (cur != null && cur !in presetBitrates) (presetBitrates + cur).sorted() else presetBitrates
    }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(18.dp),
        color = palette.cardBackground,
        border = BorderStroke(0.5.dp, palette.hairline)
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 11.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            // Top status row + clean inline battery readout
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                HeroLiveStatusIndicator(ble = ble, state = state)
                Spacer(Modifier.weight(1f))
                if (state.isScanning || state.phase == ConnectionPhase.CONNECTING || state.phase == ConnectionPhase.HANDSHAKING) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(14.dp),
                        strokeWidth = 1.8.dp,
                        color = palette.textSecondary
                    )
                } else {
                    BatteryInlineLabel(
                        percent = state.batteryPercent,
                        isCharging = state.isCharging,
                        onTap = { ble.probeNow() }
                    )
                }
            }

            // Hero duration numeral + inline Bitrate & Split quick pills
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                HeroDurationNumeral(ble = ble, isLiveCounting = state.phase == ConnectionPhase.STREAMING)
                Spacer(Modifier.weight(1f))
                if (state.hasBondedDevice) {
                    Box {
                        Surface(
                            shape = CircleShape,
                            color = palette.pillBackground,
                            border = BorderStroke(0.5.dp, palette.hairline),
                            modifier = Modifier
                                .height(28.dp)
                                .clip(CircleShape)
                                .clickable { bitrateMenuExpanded = true }
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(3.dp)
                            ) {
                                Text(
                                    text = state.audioBitrate?.let { "${it / 1000}k" } ?: "码率",
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.textPrimary,
                                    style = TextStyle(fontFeatureSettings = "tnum")
                                )
                                Icon(
                                    imageVector = Icons.Rounded.UnfoldMore,
                                    contentDescription = "录音码率",
                                    tint = palette.textSecondary,
                                    modifier = Modifier.size(12.dp)
                                )
                            }
                        }
                        DropdownMenu(
                            expanded = bitrateMenuExpanded,
                            onDismissRequest = { bitrateMenuExpanded = false }
                        ) {
                            bitrateOptions.forEach { bps ->
                                val label = when (bps) {
                                    16000 -> "16 kbps · 省电"
                                    24000 -> "24 kbps · 均衡"
                                    32000 -> "32 kbps · 标准"
                                    48000 -> "48 kbps · 高清"
                                    64000 -> "64 kbps · 极清"
                                    else -> "${bps / 1000} kbps"
                                }
                                DropdownMenuItem(
                                    text = { Text(label) },
                                    trailingIcon = if (state.audioBitrate == bps) {
                                        { Icon(Icons.Rounded.Check, contentDescription = null, modifier = Modifier.size(16.dp)) }
                                    } else null,
                                    onClick = {
                                        bitrateMenuExpanded = false
                                        ble.setAudioBitrate(bps)
                                    }
                                )
                            }
                        }
                    }

                    Spacer(Modifier.width(8.dp))

                    val splitEnabled = state.activeRecordingFileName != null || showSplitDone
                    Surface(
                        shape = CircleShape,
                        color = palette.pillBackground,
                        border = BorderStroke(0.5.dp, palette.hairline),
                        modifier = Modifier
                            .height(28.dp)
                            .alpha(if (splitEnabled) 1f else 0.38f)
                            .clip(CircleShape)
                            .clickable(enabled = splitEnabled) {
                                ble.splitSegmentNow()
                                haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                showSplitDone = true
                                scope.launch {
                                    delay(1100)
                                    showSplitDone = false
                                }
                            }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp)
                        ) {
                            Icon(
                                imageVector = if (showSplitDone) Icons.Rounded.Check else Icons.Default.ContentCut,
                                contentDescription = "切段",
                                tint = if (showSplitDone) palette.liveGreen else palette.textPrimary,
                                modifier = Modifier.size(12.dp)
                            )
                            Text(
                                text = if (showSplitDone) "已切段" else "切段",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = if (showSplitDone) palette.liveGreen else palette.textPrimary
                            )
                        }
                    }
                }
            }

            HeroActionRow(
                ble = ble,
                state = state,
                modifier = Modifier.padding(top = 2.dp)
            )
        }
    }
}

// MARK: - Single-Row Compact Action Bar (Inside Top Hero Card, 1:1 iOS Parity)

@Composable
private fun HeroActionRow(
    ble: BeeBLEManager,
    state: BeeUiState,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    val haptic = LocalHapticFeedback.current
    val activeMeeting = state.activeMeeting
    var showSecretsSheet by remember { mutableStateOf(false) }
    var nowMs by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(activeMeeting?.isActivelyRecording) {
        while (activeMeeting != null && activeMeeting.isActivelyRecording) {
            nowMs = System.currentTimeMillis()
            delay(1000L)
        }
    }

    if (showSecretsSheet) {
        DeviceSecretsImportSheet(
            ble = ble,
            onDismiss = { showSecretsSheet = false }
        )
    }

    Row(
        modifier = modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        if (!state.hasBondedDevice && !state.secretsLoaded) {
            Surface(
                shape = CircleShape,
                color = palette.textPrimary,
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable { showSecretsSheet = true }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center
                ) {
                    Icon(
                        imageVector = Icons.Default.Key,
                        contentDescription = null,
                        tint = palette.groupedBackground,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text = "导入设备密钥",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.groupedBackground
                    )
                }
            }
        } else if (!state.hasBondedDevice) {
            Surface(
                shape = CircleShape,
                color = palette.textPrimary,
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable {
                        if (state.isScanning) ble.stopScan() else ble.startScanAndPair()
                    }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.BluetoothSearching,
                        contentDescription = null,
                        tint = palette.groupedBackground,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text = if (state.isScanning) "停止扫描" else "绑定 Bee Frontier",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.groupedBackground
                    )
                }
            }
        } else if (activeMeeting != null) {
            Surface(
                shape = CircleShape,
                color = if (activeMeeting.isPaused) palette.markAccent else palette.pillBackground,
                border = if (!activeMeeting.isPaused) BorderStroke(0.5.dp, palette.hairline) else null,
                modifier = Modifier
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable { ble.toggleMeetingPause("manual_button") }
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center
                ) {
                    Icon(
                        imageVector = if (activeMeeting.isPaused) Icons.Default.PlayArrow else Icons.Default.Pause,
                        contentDescription = null,
                        tint = if (activeMeeting.isPaused) Color.White else palette.textPrimary,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        text = if (activeMeeting.isPaused) "继续" else "暂停",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        color = if (activeMeeting.isPaused) Color.White else palette.textPrimary
                    )
                }
            }

            val elapsedText = AdtsDurationCalculator.formatTime(activeMeeting.elapsedDuration(nowMs))
            Surface(
                shape = CircleShape,
                color = if (activeMeeting.isPaused) palette.pillBackground else palette.recordAccent,
                border = if (activeMeeting.isPaused) BorderStroke(0.5.dp, palette.hairline) else null,
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable { ble.endMeeting("manual_button") }
            ) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier.padding(horizontal = 10.dp)
                ) {
                    Text(
                        text = "结束会议 · $elapsedText",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        color = if (activeMeeting.isPaused) palette.textPrimary else Color.White,
                        style = TextStyle(fontFeatureSettings = "tnum")
                    )
                }
            }

            Surface(
                shape = CircleShape,
                color = palette.pillBackground,
                border = BorderStroke(0.5.dp, palette.hairline),
                modifier = Modifier
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable {
                        ble.markHighlightNow("manual_button")
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    }
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 13.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    Icon(
                        imageVector = Icons.Default.Bookmark,
                        contentDescription = "标重点",
                        tint = palette.markAccent,
                        modifier = Modifier.size(15.dp)
                    )
                    if (state.todayBookmarkCount > 0) {
                        Text(
                            text = "${state.todayBookmarkCount}",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.textPrimary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                    }
                }
            }
        } else {
            Surface(
                shape = CircleShape,
                color = if (state.desiredRecording) palette.pillBackground else palette.recordAccent,
                border = if (state.desiredRecording) BorderStroke(0.5.dp, palette.hairline) else null,
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable { ble.toggleDesiredRecording() }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                    modifier = Modifier.padding(horizontal = 6.dp)
                ) {
                    Icon(
                        imageVector = if (state.desiredRecording) Icons.Default.Stop else Icons.Default.FiberManualRecord,
                        contentDescription = null,
                        tint = if (state.desiredRecording) palette.textPrimary else Color.White,
                        modifier = Modifier.size(15.dp)
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        text = if (state.desiredRecording) "停止录音" else "开始录音",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        color = if (state.desiredRecording) palette.textPrimary else Color.White
                    )
                }
            }

            Surface(
                shape = CircleShape,
                color = palette.pillBackground,
                border = BorderStroke(0.5.dp, palette.hairline),
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable {
                        ble.markHighlightNow("manual_button")
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                    modifier = Modifier.padding(horizontal = 6.dp)
                ) {
                    Icon(
                        imageVector = Icons.Default.Bookmark,
                        contentDescription = null,
                        tint = palette.markAccent,
                        modifier = Modifier.size(14.dp)
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        text = if (state.todayBookmarkCount > 0) "重点 · ${state.todayBookmarkCount}" else "标重点",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        color = palette.textPrimary,
                        style = TextStyle(fontFeatureSettings = "tnum")
                    )
                }
            }

            Surface(
                shape = CircleShape,
                color = palette.pillBackground,
                border = BorderStroke(0.5.dp, palette.hairline),
                modifier = Modifier
                    .weight(1f)
                    .height(36.dp)
                    .clip(CircleShape)
                    .clickable { ble.startMeeting("manual_button") }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                    modifier = Modifier.padding(horizontal = 6.dp)
                ) {
                    Icon(
                        imageVector = Icons.Default.Groups,
                        contentDescription = null,
                        tint = palette.textSecondary,
                        modifier = Modifier.size(15.dp)
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        text = "开始会议",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        color = palette.textPrimary
                    )
                }
            }
        }
    }
}

@Composable
private fun HeroLiveStatusIndicator(ble: BeeBLEManager, state: BeeUiState) {
    val palette = LocalBeePalette.current
    val t by ble.telemetry.collectAsState()
    val draft = state.activeMeeting

    val dotColor = when {
        state.isRecordingVoiceMemo -> palette.memoAccent
        state.isInNightSleep && state.phase == ConnectionPhase.CONNECTED_MUTED -> Color(0xFF5E5CE6)
        draft != null && draft.isPaused -> palette.markAccent
        state.phase == ConnectionPhase.STREAMING -> when {
            t.isVoiceGateStandby -> palette.liveGreen
            t.silenceThresholdSeconds > 0 && t.silenceElapsedSeconds >= 3 -> palette.markAccent
            else -> palette.recordAccent
        }
        state.phase == ConnectionPhase.IDLE || state.phase == ConnectionPhase.BLUETOOTH_UNAVAILABLE -> palette.textTertiary
        else -> palette.markAccent
    }

    val label = when {
        state.isRecordingVoiceMemo -> "语音备忘"
        state.isInNightSleep && state.phase == ConnectionPhase.CONNECTED_MUTED ->
            BeeBLEManager.recordScheduleSleepStatusLabel(
                startMinute = state.recordScheduleStartMinute,
                endMinute = state.recordScheduleEndMinute,
                recordWeekdays = state.recordScheduleWeekdays
            )
        draft != null && draft.isPaused -> "会议已暂停"
        draft != null && state.phase == ConnectionPhase.STREAMING -> when {
            t.silenceThresholdSeconds > 0 && t.silenceElapsedSeconds >= 3 ->
                "会议中 · 安静 ${min(t.silenceElapsedSeconds, t.silenceThresholdSeconds)}/${t.silenceThresholdSeconds}s"
            else -> "会议录音中"
        }
        state.phase == ConnectionPhase.STREAMING -> when {
            t.isVoiceGateStandby -> "监听待命"
            t.silenceThresholdSeconds > 0 && t.silenceElapsedSeconds >= 3 ->
                "安静中 · ${min(t.silenceElapsedSeconds, t.silenceThresholdSeconds)}/${t.silenceThresholdSeconds}s"
            else -> "录音中"
        }
        state.phase == ConnectionPhase.CONNECTED_MUTED -> "未录音"
        state.phase == ConnectionPhase.WAITING_RECONNECT -> "等待重连"
        state.phase == ConnectionPhase.SCANNING -> "搜索中…"
        state.phase == ConnectionPhase.CONNECTING || state.phase == ConnectionPhase.HANDSHAKING -> "连接中…"
        state.phase == ConnectionPhase.BLUETOOTH_UNAVAILABLE -> "蓝牙未开"
        else -> "未绑定"
    }

    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
        Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(dotColor))
        Text(
            text = label,
            fontSize = 13.sp,
            fontWeight = FontWeight.Medium,
            color = palette.textSecondary,
            style = TextStyle(fontFeatureSettings = "tnum")
        )
    }
}

@Composable
private fun HeroDurationNumeral(ble: BeeBLEManager, isLiveCounting: Boolean) {
    val palette = LocalBeePalette.current
    val t by ble.telemetry.collectAsState()
    val liveActive = isLiveCounting && !t.isVoiceGateStandby

    var lastFrameAnchorMs by remember { mutableLongStateOf(System.currentTimeMillis()) }
    var lastFrameCount by remember { mutableIntStateOf(t.totalFrames) }
    var displayedSeconds by remember { mutableIntStateOf(0) }

    LaunchedEffect(t.totalFrames) {
        if (t.totalFrames != lastFrameCount) {
            lastFrameCount = t.totalFrames
            lastFrameAnchorMs = System.currentTimeMillis()
        }
        if (t.totalFrames == 0) {
            displayedSeconds = 0
        } else {
            val baseSec = ((t.totalFrames * 1024.0) / max(t.sampleRate, 1)).toInt()
            if (baseSec > displayedSeconds) displayedSeconds = baseSec
        }
    }

    LaunchedEffect(liveActive) {
        if (!liveActive) return@LaunchedEffect
        while (true) {
            delay(100L)
            if (t.totalFrames == 0) {
                displayedSeconds = 0
            } else {
                val dtSec = ((System.currentTimeMillis() - lastFrameAnchorMs) / 1000.0).coerceIn(0.0, 1.2)
                val target = (((t.totalFrames * 1024.0) / max(t.sampleRate, 1)) + dtSec).toInt()
                if (target > displayedSeconds) displayedSeconds = target
            }
        }
    }

    val text = AdtsDurationCalculator.formatTime(displayedSeconds.toDouble())
    Row(verticalAlignment = Alignment.CenterVertically) {
        text.forEachIndexed { idx, ch ->
            AnimatedContent(
                targetState = ch,
                transitionSpec = {
                    (slideInVertically(animationSpec = tween(220)) { it } + fadeIn(tween(180)))
                        .togetherWith(slideOutVertically(animationSpec = tween(220)) { -it } + fadeOut(tween(150)))
                },
                label = "heroDigit_$idx"
            ) { digit ->
                Text(
                    text = digit.toString(),
                    fontSize = 30.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.textPrimary,
                    style = TextStyle(fontFeatureSettings = "tnum")
                )
            }
        }
    }
}

@Composable
private fun BatteryInlineLabel(percent: Int?, isCharging: Boolean, onTap: () -> Unit) {
    val palette = LocalBeePalette.current
    val icon = when {
        isCharging -> Icons.Default.BatteryChargingFull
        percent != null && percent >= 85 -> Icons.Default.BatteryFull
        else -> Icons.Default.BatteryStd
    }
    val iconTint = when {
        isCharging -> palette.liveGreen
        percent != null && percent <= 15 -> palette.recordAccent
        else -> palette.textSecondary
    }
    Row(
        modifier = Modifier
            .clip(RoundedCornerShape(6.dp))
            .clickable(onClick = onTap)
            .padding(horizontal = 4.dp, vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp)
    ) {
        Icon(imageVector = icon, contentDescription = "电量", tint = iconTint, modifier = Modifier.size(15.dp))
        Text(
            text = if (isCharging) "充电中" else (percent?.let { "$it%" } ?: "—"),
            fontSize = 13.sp,
            fontWeight = FontWeight.Medium,
            color = if (isCharging) palette.liveGreen else palette.textSecondary,
            style = TextStyle(fontFeatureSettings = "tnum")
        )
    }
}

// MARK: - Day Meeting Span & List Grouping Model (1:1 iOS Parity)

private enum class DayMeetingStatus { FINISHED, RECORDING, PAUSED }

private data class DayMeetingSpan(
    val id: String,
    val startEpochMs: Long,
    val endEpochMs: Long,
    val effectiveSegments: List<BeeMeetingSegment>,
    val status: DayMeetingStatus
) {
    val pauseCount: Int get() = max(0, effectiveSegments.size - 1)
    val effectiveDurationSeconds: Double get() = effectiveSegments.sumOf { it.durationSeconds }

    fun overlaps(segment: RecordedSegment, isLiveSegment: Boolean, nowMs: Long): Boolean {
        if (segment.isVoiceMemo) return false
        val segStartMs = segment.createdAtMs
        val rawDurMs = (max(segment.durationSeconds, 0.0) * 1000.0).roundToInt().toLong()
        val segEndMs = if (isLiveSegment) max(segStartMs + rawDurMs, nowMs) else (segStartMs + max(rawDurMs, 1000L))
        val segDurMs = max(segEndMs - segStartMs, 1000L)

        if (status == DayMeetingStatus.RECORDING && isLiveSegment) {
            val curIv = effectiveSegments.lastOrNull()
            if (curIv != null && segEndMs >= curIv.startEpochMs && segStartMs >= (curIv.startEpochMs - 2500L)) {
                return true
            }
        }

        var totalOverlapMs = 0L
        for (iv in effectiveSegments) {
            val lo = max(segStartMs, iv.startEpochMs)
            val hi = min(segEndMs, iv.endEpochMs)
            if (hi > lo) totalOverlapMs += (hi - lo)
        }
        val minRequiredMs = min(3500L, max(1000L, segDurMs / 2L))
        return totalOverlapMs >= minRequiredMs
    }

    val headerTitleText: String
        get() {
            val fmt = SimpleDateFormat("HH:mm", Locale.US)
            val startStr = fmt.format(Date(startEpochMs))
            return when (status) {
                DayMeetingStatus.RECORDING -> "会议进行中 · $startStr 起"
                DayMeetingStatus.PAUSED -> "会议已暂停 · $startStr 起"
                DayMeetingStatus.FINISHED -> {
                    val endStr = fmt.format(Date(endEpochMs))
                    if (startStr == endStr) "会议 · $startStr" else "会议 · $startStr–$endStr"
                }
            }
        }

    fun headerMetaText(segmentCount: Int): String = when (status) {
        DayMeetingStatus.RECORDING, DayMeetingStatus.PAUSED ->
            if (segmentCount > 0) "$segmentCount 段" else "等待人声"
        DayMeetingStatus.FINISHED -> {
            val durStr = AdtsDurationCalculator.formatTime(effectiveDurationSeconds)
            val prefix = if (pauseCount > 0) "有效 $durStr" else durStr
            if (segmentCount > 0) "$prefix · $segmentCount 段" else prefix
        }
    }
}

private sealed class DayListBlock(open val id: String, open val anchorMs: Long) {
    data class MeetingGroup(
        override val id: String,
        override val anchorMs: Long,
        val span: DayMeetingSpan,
        val segments: List<RecordedSegment>
    ) : DayListBlock(id, anchorMs)

    data class RegularGroup(
        override val id: String,
        override val anchorMs: Long,
        val segments: List<RecordedSegment>
    ) : DayListBlock(id, anchorMs)
}

private fun dayBoundsMsForKey(dateKey: String): Pair<Long, Long> {
    val parsed = try { SimpleDateFormat("yyyy-MM-dd", Locale.US).parse(dateKey) } catch (_: Exception) { null }
    val cal = Calendar.getInstance().apply {
        if (parsed != null) time = parsed
        set(Calendar.HOUR_OF_DAY, 0)
        set(Calendar.MINUTE, 0)
        set(Calendar.SECOND, 0)
        set(Calendar.MILLISECOND, 0)
    }
    val startMs = cal.timeInMillis
    cal.add(Calendar.DAY_OF_YEAR, 1)
    return startMs to cal.timeInMillis
}

// MARK: - Day Switcher + Left 24h Reverse-Chronological Timeline Rail + Recordings List

@Composable
private fun RecordingsSection(
    ble: BeeBLEManager,
    state: BeeUiState,
    player: AudioPreviewPlayer,
    bottomClearanceDp: Int,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    val todayKey = remember { DayDateHelper.todayKey() }
    val availableDateKeys = remember(state.segments, state.meetings, state.activeMeeting, todayKey) {
        val keys = HashSet<String>()
        state.segments.forEach { keys.add(it.dateFolder) }
        state.meetings.forEach { keys.add(it.dateFolder) }
        state.activeMeeting?.let { draft ->
            keys.add(SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(draft.startedAtEpochMs)))
        }
        keys.add(todayKey)
        keys.sorted()
    }
    var selectedDateKey by remember { mutableStateOf("") }
    val activeDateKey = remember(selectedDateKey, availableDateKeys, state.segments, state.meetings, state.activeMeeting, todayKey) {
        when {
            selectedDateKey.isNotEmpty() && selectedDateKey in availableDateKeys -> selectedDateKey
            state.activeMeeting != null || state.segments.any { it.dateFolder == todayKey } || state.meetings.any { it.dateFolder == todayKey } -> todayKey
            else -> state.segments.firstOrNull()?.dateFolder ?: state.meetings.lastOrNull()?.dateFolder ?: todayKey
        }
    }

    val dayBounds = remember(activeDateKey) { dayBoundsMsForKey(activeDateKey) }
    val daySegments = remember(state.segments, activeDateKey) {
        state.segments.filter { it.dateFolder == activeDateKey }
    }
    val dayBookmarks = remember(state.bookmarks, activeDateKey) {
        state.bookmarks.filter { it.ts.startsWith(activeDateKey) }
    }
    val dayMeetings = remember(state.meetings, state.activeMeeting, dayBounds, daySegments, state.activeRecordingFileName) {
        val nowMs = System.currentTimeMillis()
        val out = ArrayList<DayMeetingSpan>()
        for (m in state.meetings) {
            if (m.endEpochMs > dayBounds.first && m.startEpochMs < dayBounds.second && daySegments.any { m.overlaps(it) }) {
                out.add(DayMeetingSpan(m.id, m.startEpochMs, m.endEpochMs, m.effectiveSegments, DayMeetingStatus.FINISHED))
            }
        }
        state.activeMeeting?.let { draft ->
            val eff = draft.completedSegments.toMutableList()
            if (draft.currentSegmentStartEpochMs != null) {
                eff.add(BeeMeetingSegment(draft.currentSegmentStartEpochMs, max(draft.currentSegmentStartEpochMs + 1000L, nowMs)))
            }
            val lastEnd = if (draft.isPaused) {
                max(draft.startedAtEpochMs + 1000L, eff.lastOrNull()?.endEpochMs ?: (draft.startedAtEpochMs + 1000L))
            } else {
                max(draft.startedAtEpochMs + 1000L, nowMs)
            }
            if (lastEnd > dayBounds.first && draft.startedAtEpochMs < dayBounds.second) {
                out.add(
                    DayMeetingSpan(
                        id = "active-${draft.startedAtEpochMs}",
                        startEpochMs = draft.startedAtEpochMs,
                        endEpochMs = lastEnd,
                        effectiveSegments = eff.ifEmpty { listOf(BeeMeetingSegment(draft.startedAtEpochMs, lastEnd)) },
                        status = if (draft.isPaused) DayMeetingStatus.PAUSED else DayMeetingStatus.RECORDING
                    )
                )
            }
        }
        out.sortedByDescending { it.startEpochMs }
    }

    val dayBlocks = remember(daySegments, dayMeetings, state.activeRecordingFileName) {
        val nowMs = System.currentTimeMillis()
        val blocks = ArrayList<DayListBlock>()
        val matchedIds = HashSet<String>()
        var curMtg: DayMeetingSpan? = null
        var curRun = ArrayList<RecordedSegment>()
        var hasOpen = false
        var bIdx = 0

        fun flush() {
            if (!hasOpen || curRun.isEmpty()) return
            val firstMs = curRun[0].createdAtMs
            val anchorFile = curRun.lastOrNull()?.fileName ?: curRun[0].fileName
            val mtg = curMtg
            if (mtg != null) {
                matchedIds.add(mtg.id)
                blocks.add(DayListBlock.MeetingGroup("mtg-${mtg.id}-$anchorFile", max(firstMs, mtg.endEpochMs), mtg, curRun.toList()))
            } else {
                blocks.add(DayListBlock.RegularGroup("reg-$anchorFile", firstMs, curRun.toList()))
            }
            bIdx++
            curRun = ArrayList()
            curMtg = null
            hasOpen = false
        }

        for (seg in daySegments) {
            val isLive = state.activeRecordingFileName == seg.fileName
            val hit = dayMeetings.firstOrNull { it.overlaps(seg, isLive, nowMs) }
            if (!hasOpen) {
                curMtg = hit
                curRun.add(seg)
                hasOpen = true
            } else if (curMtg?.id == hit?.id) {
                curRun.add(seg)
            } else {
                flush()
                curMtg = hit
                curRun.add(seg)
                hasOpen = true
            }
        }
        flush()

        val unmatched = dayMeetings.filter { it.status != DayMeetingStatus.FINISHED && it.id !in matchedIds }.map { mtg ->
            DayListBlock.MeetingGroup("mtg-empty-${mtg.id}", mtg.endEpochMs, mtg, emptyList())
        }
        if (unmatched.isNotEmpty()) {
            blocks.addAll(unmatched)
            blocks.sortByDescending { it.anchorMs }
        }
        blocks
    }

    val liveDateKey = remember(state.activeRecordingFileName, state.segments, state.activeMeeting) {
        val draft = state.activeMeeting
        if (draft != null && !draft.isPaused) {
            SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(draft.startedAtEpochMs))
        } else {
            state.activeRecordingFileName?.let { active -> state.segments.firstOrNull { it.fileName == active }?.dateFolder }
        }
    }
    val countsByDate = remember(state.segments) {
        state.segments.groupingBy { it.dateFolder }.eachCount()
    }

    val playingSeg by player.currentSegment.collectAsState()
    val isPlaying by player.isPlaying.collectAsState()
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()

    val itemIndexByTargetId = remember(dayBlocks) {
        val map = HashMap<String, Int>()
        var idx = 0
        for (block in dayBlocks) {
            when (block) {
                is DayListBlock.RegularGroup -> {
                    for (seg in block.segments) {
                        map[seg.fileName] = idx++
                    }
                    idx++ // block spacer
                }
                is DayListBlock.MeetingGroup -> {
                    map["meeting-${block.span.id}"] = idx
                    idx++ // meeting header
                    if (block.segments.isEmpty()) {
                        idx++ // placeholder row
                    } else {
                        for (seg in block.segments) {
                            map[seg.fileName] = idx++
                        }
                    }
                    idx++ // block spacer
                }
            }
        }
        map
    }

    if (state.segments.isEmpty() && state.meetings.isEmpty() && state.activeMeeting == null) {
        Box(modifier = modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Default.GraphicEq, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(36.dp))
                Text("还没有录音", fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)
                Text(
                    "连上 Bee 说话即自动录音，长按机身键可随时留下一条语音备忘。",
                    fontSize = 13.sp,
                    color = palette.textSecondary,
                    modifier = Modifier.padding(horizontal = 36.dp)
                )
            }
        }
        return
    }

    Column(modifier = modifier.fillMaxSize()) {
        DaySwitcherBar(
            dateKeys = availableDateKeys,
            selectedDateKey = activeDateKey,
            liveDateKey = liveDateKey,
            isLiveMemo = state.isRecordingVoiceMemo,
            selectedDayCount = daySegments.size,
            countsByDate = countsByDate,
            onSelectDate = { selectedDateKey = it },
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp)
        )

        Row(modifier = Modifier.weight(1f).fillMaxWidth()) {
            DayTimelineRail(
                isToday = activeDateKey == todayKey,
                dayStartMs = dayBounds.first,
                daySegments = daySegments,
                dayBookmarks = dayBookmarks,
                dayMeetings = dayMeetings,
                activeFileName = state.activeRecordingFileName,
                playingFileName = playingSeg?.fileName,
                onSelectTarget = { targetId, animated ->
                    val idx = itemIndexByTargetId[targetId]
                    if (idx != null && idx >= 0) {
                        scope.launch {
                            if (animated) listState.animateScrollToItem(idx) else listState.scrollToItem(idx)
                        }
                    }
                },
                modifier = Modifier
                    .fillMaxHeight()
                    .padding(start = 8.dp, top = 8.dp, bottom = 12.dp)
                    .zIndex(10f)
            )

            if (dayBlocks.isEmpty()) {
                Box(
                    modifier = Modifier.weight(1f).fillMaxHeight().padding(bottom = bottomClearanceDp.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(Icons.Default.GraphicEq, contentDescription = null, tint = palette.textTertiary, modifier = Modifier.size(28.dp))
                        Text("${DayDateHelper.shortLabel(activeDateKey)}还没有录音", fontSize = 14.sp, color = palette.textSecondary)
                    }
                }
            } else {
                LazyColumn(
                    state = listState,
                    contentPadding = PaddingValues(start = 8.dp, end = 16.dp, top = 4.dp, bottom = bottomClearanceDp.dp),
                    verticalArrangement = Arrangement.spacedBy(0.dp),
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxHeight()
                ) {
                    dayBlocks.forEach { block ->
                        when (block) {
                            is DayListBlock.RegularGroup -> {
                                items(items = block.segments, key = { "${block.id}-${it.fileName}" }) { seg ->
                                    val isFirst = seg == block.segments.firstOrNull()
                                    val isLast = seg == block.segments.lastOrNull()
                                    val shape = RoundedCornerShape(
                                        topStart = if (isFirst) 14.dp else 0.dp,
                                        topEnd = if (isFirst) 14.dp else 0.dp,
                                        bottomStart = if (isLast) 14.dp else 0.dp,
                                        bottomEnd = if (isLast) 14.dp else 0.dp
                                    )
                                    val bmCount = remember(seg.fileName, state.bookmarks) {
                                        ble.bookmarkMarkers(seg).size
                                    }
                                    RecordingRowItem(
                                        segment = seg,
                                        shape = shape,
                                        showDivider = !isLast,
                                        isLiveRecording = state.activeRecordingFileName == seg.fileName,
                                        isActive = playingSeg?.fileName == seg.fileName,
                                        isPlaying = playingSeg?.fileName == seg.fileName && isPlaying,
                                        bookmarkCount = bmCount,
                                        meetingBarColor = null,
                                        ble = ble,
                                        player = player,
                                        onTogglePlay = { player.togglePlay(seg) },
                                        onDelete = {
                                            if (playingSeg?.fileName == seg.fileName) player.stop()
                                            ble.deleteSegment(seg)
                                        }
                                    )
                                }
                                item(key = "${block.id}-spacer") {
                                    Spacer(Modifier.height(10.dp))
                                }
                            }
                            is DayListBlock.MeetingGroup -> {
                                val span = block.span
                                val barColor = when (span.status) {
                                    DayMeetingStatus.RECORDING -> palette.recordAccent
                                    DayMeetingStatus.PAUSED -> palette.markAccent
                                    DayMeetingStatus.FINISHED -> palette.textPrimary.copy(alpha = 0.28f)
                                }
                                item(key = "${block.id}-hdr") {
                                    MeetingGroupHeaderRow(span = span, segmentCount = block.segments.size)
                                }
                                if (block.segments.isEmpty()) {
                                    item(key = "${block.id}-empty") {
                                        EmptyMeetingPlaceholderCard(status = span.status, barColor = barColor)
                                    }
                                } else {
                                    items(items = block.segments, key = { "${block.id}-${it.fileName}" }) { seg ->
                                        val isFirst = seg == block.segments.firstOrNull()
                                        val isLast = seg == block.segments.lastOrNull()
                                        val shape = RoundedCornerShape(
                                            topStart = if (isFirst) 14.dp else 0.dp,
                                            topEnd = if (isFirst) 14.dp else 0.dp,
                                            bottomStart = if (isLast) 14.dp else 0.dp,
                                            bottomEnd = if (isLast) 14.dp else 0.dp
                                        )
                                        val bmCount = remember(seg.fileName, state.bookmarks) {
                                            ble.bookmarkMarkers(seg).size
                                        }
                                        RecordingRowItem(
                                            segment = seg,
                                            shape = shape,
                                            showDivider = !isLast,
                                            isLiveRecording = state.activeRecordingFileName == seg.fileName,
                                            isActive = playingSeg?.fileName == seg.fileName,
                                            isPlaying = playingSeg?.fileName == seg.fileName && isPlaying,
                                            bookmarkCount = bmCount,
                                            meetingBarColor = barColor,
                                            ble = ble,
                                            player = player,
                                            onTogglePlay = { player.togglePlay(seg) },
                                            onDelete = {
                                                if (playingSeg?.fileName == seg.fileName) player.stop()
                                                ble.deleteSegment(seg)
                                            }
                                        )
                                    }
                                }
                                item(key = "${block.id}-spacer") {
                                    Spacer(Modifier.height(10.dp))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun MeetingGroupHeaderRow(span: DayMeetingSpan, segmentCount: Int) {
    val palette = LocalBeePalette.current
    val titleColor = when (span.status) {
        DayMeetingStatus.RECORDING -> palette.recordAccent
        DayMeetingStatus.PAUSED -> palette.markAccent
        DayMeetingStatus.FINISHED -> palette.textPrimary
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 8.dp, end = 8.dp, top = 4.dp, bottom = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp)
    ) {
        when (span.status) {
            DayMeetingStatus.RECORDING -> Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(palette.recordAccent))
            DayMeetingStatus.PAUSED -> Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(palette.markAccent))
            DayMeetingStatus.FINISHED -> Icon(
                imageVector = Icons.Default.Groups,
                contentDescription = null,
                tint = palette.textPrimary.copy(alpha = 0.75f),
                modifier = Modifier.size(13.dp)
            )
        }
        Text(
            text = span.headerTitleText,
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            color = titleColor,
            style = TextStyle(fontFeatureSettings = "tnum")
        )
        Spacer(Modifier.weight(1f))
        Text(
            text = span.headerMetaText(segmentCount),
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            color = palette.textSecondary,
            style = TextStyle(fontFeatureSettings = "tnum")
        )
    }
}

@Composable
private fun EmptyMeetingPlaceholderCard(status: DayMeetingStatus, barColor: Color) {
    val palette = LocalBeePalette.current
    val text = when (status) {
        DayMeetingStatus.RECORDING -> "正在监听人声，说话即自动归入本场会议"
        DayMeetingStatus.PAUSED -> "会议已暂停，点顶部「继续会议」恢复录音"
        DayMeetingStatus.FINISHED -> "本场会议时间窗内无独立录音切片"
    }
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = palette.cardBackground,
        border = BorderStroke(0.5.dp, palette.hairline),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(modifier = Modifier.width(2.5.dp).height(22.dp).clip(CircleShape).background(barColor))
            Text(text = text, fontSize = 12.sp, color = palette.textSecondary)
        }
    }
}

@Composable
private fun DaySwitcherBar(
    dateKeys: List<String>,
    selectedDateKey: String,
    liveDateKey: String?,
    isLiveMemo: Boolean,
    selectedDayCount: Int,
    countsByDate: Map<String, Int>,
    onSelectDate: (String) -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    var showOverflow by remember { mutableStateOf(false) }

    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Row(
            modifier = Modifier.weight(1f).horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            dateKeys.forEach { key ->
                val selected = key == selectedDateKey
                val isLive = key == liveDateKey
                Surface(
                    shape = CircleShape,
                    color = if (selected) palette.textPrimary else palette.cardBackground,
                    border = if (!selected) BorderStroke(0.5.dp, palette.hairline) else null,
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable { onSelectDate(key) }
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 11.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        if (isLive) {
                            Box(
                                modifier = Modifier
                                    .size(5.dp)
                                    .clip(CircleShape)
                                    .background(if (isLiveMemo) palette.memoAccent else palette.liveGreen)
                            )
                        }
                        Text(
                            text = DayDateHelper.shortLabel(key),
                            fontSize = 12.sp,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                            color = if (selected) palette.groupedBackground else palette.textSecondary,
                            style = TextStyle(fontFeatureSettings = "tnum")
                        )
                    }
                }
            }
        }

        Text(
            text = "$selectedDayCount 段",
            fontSize = 12.sp,
            color = palette.textTertiary,
            style = TextStyle(fontFeatureSettings = "tnum")
        )

        if (dateKeys.size > 4) {
            Box {
                Surface(
                    shape = CircleShape,
                    color = palette.cardBackground,
                    border = BorderStroke(0.5.dp, palette.hairline),
                    modifier = Modifier
                        .size(26.dp)
                        .clip(CircleShape)
                        .clickable { showOverflow = true }
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(Icons.Outlined.CalendarToday, contentDescription = "选择日期", tint = palette.textSecondary, modifier = Modifier.size(13.dp))
                    }
                }
                DropdownMenu(expanded = showOverflow, onDismissRequest = { showOverflow = false }) {
                    dateKeys.reversed().forEach { key ->
                        val cnt = countsByDate[key] ?: 0
                        DropdownMenuItem(
                            text = { Text("${DayDateHelper.shortLabel(key)} ($cnt 段)") },
                            trailingIcon = if (key == selectedDateKey) {
                                { Icon(Icons.Rounded.Check, contentDescription = null, modifier = Modifier.size(16.dp)) }
                            } else null,
                            onClick = {
                                showOverflow = false
                                onSelectDate(key)
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DayTimelineRail(
    isToday: Boolean,
    dayStartMs: Long,
    daySegments: List<RecordedSegment>,
    dayBookmarks: List<BeeBookmark>,
    dayMeetings: List<DayMeetingSpan>,
    activeFileName: String?,
    playingFileName: String?,
    onSelectTarget: (String, Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    val haptic = LocalHapticFeedback.current
    val density = LocalDensity.current

    var isScrubbing by remember { mutableStateOf(false) }
    var scrubSeconds by remember { mutableStateOf<Double?>(null) }
    var lastScrolledTarget by remember { mutableStateOf<String?>(null) }

    fun secsSinceMidnight(epochMs: Long): Double {
        val cal = Calendar.getInstance().apply { timeInMillis = epochMs }
        return cal.get(Calendar.HOUR_OF_DAY) * 3600.0 + cal.get(Calendar.MINUTE) * 60.0 + cal.get(Calendar.SECOND)
    }

    fun clampedDaySeconds(epochMs: Long): Double {
        val sec = (epochMs - dayStartMs) / 1000.0
        return sec.coerceIn(0.0, DAY_SECONDS)
    }

    fun nearestTarget(targetSec: Double): Pair<String, Double>? {
        var bestId: String? = null
        var bestMid = 0.0
        var bestDist = Double.MAX_VALUE
        for (seg in daySegments) {
            val mid = secsSinceMidnight(seg.createdAtMs) + seg.durationSeconds * 0.5
            val d = abs(mid - targetSec)
            if (d < bestDist) {
                bestDist = d
                bestId = seg.fileName
                bestMid = mid
            }
        }
        val nowMs = System.currentTimeMillis()
        for (mtg in dayMeetings) {
            val hasSeg = daySegments.any { mtg.overlaps(it, it.fileName == activeFileName, nowMs) }
            if (!hasSeg) {
                val mid = (clampedDaySeconds(mtg.startEpochMs) + clampedDaySeconds(mtg.endEpochMs)) * 0.5
                val d = abs(mid - targetSec)
                if (d < bestDist) {
                    bestDist = d
                    bestId = "meeting-${mtg.id}"
                    bestMid = mid
                }
            }
        }
        return bestId?.let { it to bestMid }
    }

    fun meetingNear(targetSec: Double): DayMeetingSpan? = dayMeetings.firstOrNull { mtg ->
        val s = clampedDaySeconds(mtg.startEpochMs)
        val e = max(clampedDaySeconds(mtg.endEpochMs), s + 60.0)
        targetSec >= (s - 45.0) && targetSec <= (e + 45.0)
    }

    fun hasRecordingNear(targetSec: Double): Boolean = daySegments.any { seg ->
        val start = secsSinceMidnight(seg.createdAtMs)
        val end = start + max(seg.durationSeconds, 60.0)
        targetSec >= (start - 90.0) && targetSec <= (end + 90.0)
    }

    fun formatHHMM(sec: Double): String {
        val c = sec.roundToInt().coerceIn(0, 86_399)
        return String.format(Locale.US, "%02d:%02d", c / 3600, (c % 3600) / 60)
    }

    val restingSeconds = remember(playingFileName, activeFileName, daySegments, dayMeetings, isToday) {
        val byPlay = playingFileName?.let { p -> daySegments.firstOrNull { it.fileName == p } }
        val byLive = activeFileName?.let { a -> daySegments.firstOrNull { it.fileName == a } }
        val anchor = byPlay ?: byLive
        when {
            anchor != null -> secsSinceMidnight(anchor.createdAtMs) + anchor.durationSeconds * 0.5
            dayMeetings.any { it.status != DayMeetingStatus.FINISHED } -> {
                clampedDaySeconds(dayMeetings.first { it.status != DayMeetingStatus.FINISHED }.endEpochMs)
            }
            daySegments.isNotEmpty() -> secsSinceMidnight(daySegments.first().createdAtMs) + daySegments.first().durationSeconds * 0.5
            dayMeetings.isNotEmpty() -> (clampedDaySeconds(dayMeetings.first().startEpochMs) + clampedDaySeconds(dayMeetings.first().endEpochMs)) * 0.5
            else -> secsSinceMidnight(System.currentTimeMillis())
        }
    }

    val currentSec = scrubSeconds ?: restingSeconds

    BoxWithConstraints(modifier = modifier.width(42.dp)) {
        val heightPx = with(density) { maxHeight.toPx().coerceAtLeast(1f) }
        val trackXPx = with(density) { 25.dp.toPx() }
        val trackWPx = with(density) { 6.dp.toPx() }

        fun yForSec(sec: Double): Float {
            val frac = (sec / DAY_SECONDS).coerceIn(0.0, 1.0)
            return ((1.0 - frac) * heightPx).toFloat()
        }

        val thumbYPx = yForSec(currentSec).coerceIn(with(density) { 8.dp.toPx() }, heightPx - with(density) { 8.dp.toPx() })

        // Reverse-chronological hour labels: 24 at top -> 00 at bottom
        listOf(24, 18, 12, 6, 0).forEach { hour ->
            val y = yForSec(hour * 3600.0).coerceIn(with(density) { 6.dp.toPx() }, heightPx - with(density) { 12.dp.toPx() })
            Text(
                text = String.format(Locale.US, "%02d", hour),
                fontSize = 9.sp,
                fontWeight = FontWeight.Medium,
                color = palette.textTertiary,
                style = TextStyle(fontFeatureSettings = "tnum"),
                modifier = Modifier.offset { IntOffset(with(density) { 2.dp.roundToPx() }, (y - with(density) { 6.dp.toPx() }).roundToInt()) }
            )
        }

        Canvas(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(daySegments, dayMeetings, heightPx) {
                    detectTapGestures { offset ->
                        val fracTop = (offset.y / heightPx).toDouble().coerceIn(0.0, 1.0)
                        val sec = (1.0 - fracTop) * DAY_SECONDS
                        nearestTarget(sec)?.let { (targetId, midSec) ->
                            scrubSeconds = midSec
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onSelectTarget(targetId, true)
                        }
                    }
                }
                .pointerInput(daySegments, dayMeetings, heightPx) {
                    detectDragGestures(
                        onDragStart = { offset ->
                            isScrubbing = true
                            val fracTop = (offset.y / heightPx).toDouble().coerceIn(0.0, 1.0)
                            val sec = (1.0 - fracTop) * DAY_SECONDS
                            scrubSeconds = sec
                            nearestTarget(sec)?.let { (targetId, _) ->
                                lastScrolledTarget = targetId
                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onSelectTarget(targetId, true)
                            }
                        },
                        onDrag = { change, _ ->
                            change.consume()
                            val fracTop = (change.position.y / heightPx).toDouble().coerceIn(0.0, 1.0)
                            val sec = (1.0 - fracTop) * DAY_SECONDS
                            scrubSeconds = sec
                            nearestTarget(sec)?.let { (targetId, _) ->
                                if (targetId != lastScrolledTarget) {
                                    lastScrolledTarget = targetId
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    onSelectTarget(targetId, false)
                                }
                            }
                        },
                        onDragEnd = {
                            isScrubbing = false
                            val landedId = lastScrolledTarget
                            val landedSec = landedId?.let { tid ->
                                daySegments.firstOrNull { it.fileName == tid }?.let { secsSinceMidnight(it.createdAtMs) + it.durationSeconds * 0.5 }
                                    ?: dayMeetings.firstOrNull { "meeting-${it.id}" == tid }?.let {
                                        (clampedDaySeconds(it.startEpochMs) + clampedDaySeconds(it.endEpochMs)) * 0.5
                                    }
                            }
                            scrubSeconds = landedSec
                            lastScrolledTarget = null
                        },
                        onDragCancel = {
                            isScrubbing = false
                            lastScrolledTarget = null
                        }
                    )
                }
        ) {
            // Track background
            drawRoundRect(
                color = palette.pillBackground,
                topLeft = Offset(trackXPx - trackWPx / 2f, 0f),
                size = Size(trackWPx, size.height),
                cornerRadius = CornerRadius(trackWPx / 2f, trackWPx / 2f)
            )

            // 6h tick notches
            for (h in listOf(18, 12, 6)) {
                val y = yForSec(h * 3600.0)
                drawRect(
                    color = palette.hairline.copy(alpha = 0.45f),
                    topLeft = Offset(trackXPx - trackWPx / 2f - 4f, y - 1f),
                    size = Size(trackWPx + 8f, 2f)
                )
            }

            // Recorded segments
            for (seg in daySegments) {
                val startSec = secsSinceMidnight(seg.createdAtMs)
                val dur = max(seg.durationSeconds, 60.0)
                val endSec = min(startSec + dur, DAY_SECONDS)
                val yTop = yForSec(endSec)
                val yBottom = yForSec(startSec)
                val h = max(yBottom - yTop, 5f)
                val clampedTop = yTop.coerceIn(0f, max(0f, size.height - h))
                val fill = when {
                    seg.fileName == activeFileName -> if (seg.isVoiceMemo) palette.memoAccent else palette.liveGreen
                    seg.fileName == playingFileName -> palette.markAccent
                    seg.isVoiceMemo -> palette.memoAccent.copy(alpha = 0.78f)
                    else -> palette.textPrimary.copy(alpha = 0.75f)
                }
                drawRoundRect(
                    color = fill,
                    topLeft = Offset(trackXPx - trackWPx / 2f, clampedTop),
                    size = Size(trackWPx, min(h, size.height - clampedTop)),
                    cornerRadius = CornerRadius(4f, 4f)
                )
            }

            // Meeting spans on the right side of the track (clean red bar; paused = soft red)
            val meetingOffsetPx = 2.5.dp.toPx()
            val meetingBarW = 2.5.dp.toPx()
            for (mtg in dayMeetings) {
                val startSec = clampedDaySeconds(mtg.startEpochMs)
                val endSec = min(max(clampedDaySeconds(mtg.endEpochMs), startSec + 60.0), DAY_SECONDS)
                val yTop = yForSec(endSec)
                val yBottom = yForSec(startSec)
                val spanH = max(yBottom - yTop, 8f)
                val clampedTop = yTop.coerceIn(0f, max(0f, size.height - spanH))
                val actualH = min(spanH, size.height - clampedTop)

                val barColor = if (mtg.status == DayMeetingStatus.PAUSED) {
                    palette.recordAccent.copy(alpha = 0.55f)
                } else {
                    palette.recordAccent
                }
                drawRoundRect(
                    color = barColor,
                    topLeft = Offset(trackXPx + trackWPx / 2f + meetingOffsetPx, clampedTop),
                    size = Size(meetingBarW, actualH),
                    cornerRadius = CornerRadius(meetingBarW / 2f, meetingBarW / 2f)
                )
            }

            // Bookmark dots on the outer right edge (amber/yellow)
            val bookmarkOffsetPx = 8.8.dp.toPx()
            for (bm in dayBookmarks) {
                val y = yForSec(secsSinceMidnight(bm.epochMs))
                drawCircle(
                    color = palette.markAccent,
                    radius = 5f,
                    center = Offset(trackXPx + trackWPx / 2f + bookmarkOffsetPx, y)
                )
            }

            // Red current wall-clock hairline (today only)
            if (isToday) {
                val nowY = yForSec(secsSinceMidnight(System.currentTimeMillis()))
                drawRoundRect(
                    color = palette.recordAccent.copy(alpha = 0.8f),
                    topLeft = Offset(trackXPx - trackWPx / 2f - 6f, nowY - 1.5f),
                    size = Size(trackWPx + 12f, 3f),
                    cornerRadius = CornerRadius(1.5f, 1.5f)
                )
            }
        }

        // Draggable scrubber thumb
        val thumbSizeDp = if (isScrubbing) 18.dp else 13.dp
        val thumbHalfPx = with(density) { (thumbSizeDp / 2).toPx() }
        Box(
            modifier = Modifier
                .offset { IntOffset((trackXPx - thumbHalfPx).roundToInt(), (thumbYPx - thumbHalfPx).roundToInt()) }
                .size(thumbSizeDp)
                .shadow(if (isScrubbing) 5.dp else 2.dp, CircleShape)
                .clip(CircleShape)
                .background(palette.cardBackground)
                .border(
                    width = if (isScrubbing) 2.dp else 1.dp,
                    color = if (isScrubbing) palette.textPrimary else palette.textPrimary.copy(alpha = 0.35f),
                    shape = CircleShape
                )
        )

        // Floating time callout pill while scrubbing (floats cleanly above List!)
        if (isScrubbing) {
            val hitMeeting = meetingNear(currentSec)
            val recorded = hitMeeting != null || hasRecordingNear(currentSec)
            val dotColor = when (hitMeeting?.status) {
                DayMeetingStatus.RECORDING, DayMeetingStatus.FINISHED -> palette.recordAccent
                DayMeetingStatus.PAUSED -> palette.recordAccent.copy(alpha = 0.60f)
                null -> if (recorded) palette.textPrimary else palette.textTertiary
            }
            val hhmm = formatHHMM(currentSec)
            val calloutLabel = when (hitMeeting?.status) {
                DayMeetingStatus.RECORDING -> "$hhmm · 会议中"
                DayMeetingStatus.PAUSED -> "$hhmm · 会议暂停"
                DayMeetingStatus.FINISHED -> "$hhmm · 会议"
                null -> if (recorded) hhmm else "$hhmm · 无录音"
            }
            val pillY = (thumbYPx - with(density) { 14.dp.toPx() }).coerceIn(0f, max(0f, heightPx - with(density) { 28.dp.toPx() }))
            Surface(
                shape = CircleShape,
                color = palette.cardBackground,
                border = BorderStroke(0.5.dp, palette.hairline),
                shadowElevation = 6.dp,
                modifier = Modifier
                    .wrapContentWidth(align = Alignment.Start, unbounded = true)
                    .offset { IntOffset(with(density) { 46.dp.roundToPx() }, pillY.roundToInt()) }
                    .zIndex(20f)
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(dotColor)
                    )
                    Text(
                        text = calloutLabel,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = if (recorded) palette.textPrimary else palette.textSecondary,
                        softWrap = false,
                        maxLines = 1,
                        style = TextStyle(fontFeatureSettings = "tnum")
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RecordingRowItem(
    segment: RecordedSegment,
    shape: RoundedCornerShape,
    showDivider: Boolean,
    isLiveRecording: Boolean,
    isActive: Boolean,
    isPlaying: Boolean,
    bookmarkCount: Int,
    meetingBarColor: Color?,
    ble: BeeBLEManager,
    player: AudioPreviewPlayer,
    onTogglePlay: () -> Unit,
    onDelete: () -> Unit
) {
    val palette = LocalBeePalette.current
    val context = LocalContext.current
    val dismissState = rememberSwipeToDismissBoxState(
        confirmValueChange = { value ->
            if (value == SwipeToDismissBoxValue.EndToStart) {
                onDelete()
                true
            } else false
        }
    )

    SwipeToDismissBox(
        state = dismissState,
        enableDismissFromStartToEnd = false,
        backgroundContent = {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .clip(shape)
                    .background(palette.recordAccent)
                    .padding(horizontal = 20.dp),
                contentAlignment = Alignment.CenterEnd
            ) {
                Icon(Icons.Default.Delete, contentDescription = "删除", tint = Color.White)
            }
        }
    ) {
        Surface(
            shape = shape,
            color = if (isActive) palette.textPrimary.copy(alpha = 0.05f) else palette.cardBackground,
            modifier = Modifier.fillMaxWidth()
        ) {
            Column {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable(onClick = onTogglePlay)
                        .padding(start = 14.dp, end = 6.dp, top = 11.dp, bottom = 11.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    if (meetingBarColor != null) {
                        Box(
                            modifier = Modifier
                                .width(2.5.dp)
                                .height(34.dp)
                                .clip(CircleShape)
                                .background(meetingBarColor)
                        )
                        Spacer(Modifier.width(10.dp))
                    }
                    val liveColor = if (segment.isVoiceMemo) palette.memoAccent else palette.liveGreen
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        // Top line: primary timestamp + badges on left, duration on right
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            if (isLiveRecording) {
                                Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(liveColor))
                            } else if (isActive) {
                                Icon(
                                    imageVector = if (isPlaying) Icons.Default.GraphicEq else Icons.Default.Pause,
                                    contentDescription = null,
                                    tint = palette.textPrimary,
                                    modifier = Modifier.size(14.dp)
                                )
                            }

                            val formattedTime = remember(segment.formattedTimeOfDay, palette.textPrimary, palette.textSecondary) {
                                val raw = segment.formattedTimeOfDay
                                val lastColon = raw.lastIndexOf(':')
                                buildAnnotatedString {
                                    if (lastColon > 0) {
                                        withStyle(SpanStyle(fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)) {
                                            append(raw.substring(0, lastColon))
                                        }
                                        withStyle(SpanStyle(fontSize = 11.5.sp, fontWeight = FontWeight.Normal, color = palette.textSecondary)) {
                                            append(raw.substring(lastColon))
                                        }
                                    } else {
                                        withStyle(SpanStyle(fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = palette.textPrimary)) {
                                            append(raw)
                                        }
                                    }
                                }
                            }
                            Text(
                                text = formattedTime,
                                style = TextStyle(fontFeatureSettings = "tnum")
                            )

                            if (segment.isVoiceMemo) {
                                Surface(shape = CircleShape, color = palette.pillBackground) {
                                    Text(
                                        text = "备忘",
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.textSecondary,
                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 1.5.dp)
                                    )
                                }
                            }

                            if (bookmarkCount > 0) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Icon(Icons.Default.Bookmark, contentDescription = null, tint = palette.markAccent, modifier = Modifier.size(11.dp))
                                    Text(
                                        text = "$bookmarkCount",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = palette.markAccent,
                                        style = TextStyle(fontFeatureSettings = "tnum")
                                    )
                                }
                            }

                            Spacer(Modifier.weight(1f))

                            if (isLiveRecording) {
                                LiveRowDurationText(ble = ble, accent = liveColor)
                            } else {
                                Text(
                                    text = segment.formattedDuration,
                                    fontSize = 14.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = if (isActive) palette.textPrimary else palette.textSecondary,
                                    style = TextStyle(fontFeatureSettings = "tnum")
                                )
                            }
                        }

                        // Bottom line: calm high-S/N micro-waveform + compact file size
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            when {
                                isLiveRecording -> LiveRowWaveformStrip(
                                    ble = ble,
                                    accent = liveColor,
                                    modifier = Modifier.weight(1f).height(22.dp)
                                )
                                isActive -> ActiveRowWaveformStrip(
                                    segment = segment,
                                    player = player,
                                    modifier = Modifier.weight(1f).height(22.dp)
                                )
                                else -> StaticRowWaveformStrip(
                                    segment = segment,
                                    modifier = Modifier.weight(1f).height(22.dp)
                                )
                            }

                            if (isLiveRecording) {
                                LiveRowSizeText(ble = ble, accent = liveColor)
                            } else {
                                Text(
                                    text = segment.formattedSize,
                                    fontSize = 11.sp,
                                    color = palette.textTertiary,
                                    style = TextStyle(fontFeatureSettings = "tnum")
                                )
                            }
                        }
                    }

                    Spacer(Modifier.width(4.dp))

                    IconButton(
                        onClick = { shareFile(context, segment.file) },
                        modifier = Modifier.size(32.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Default.MoreHoriz,
                            contentDescription = "分享音频",
                            tint = palette.textTertiary,
                            modifier = Modifier.size(18.dp)
                        )
                    }
                }
                if (showDivider) {
                    HorizontalDivider(
                        modifier = Modifier.padding(start = 14.dp),
                        thickness = 0.5.dp,
                        color = palette.hairline
                    )
                }
            }
        }
    }
}

@Composable
private fun LiveRowSizeText(ble: BeeBLEManager, accent: Color) {
    val t by ble.telemetry.collectAsState()
    Text(
        text = t.currentSegmentSizeText,
        fontSize = 11.sp,
        color = accent,
        style = TextStyle(fontFeatureSettings = "tnum")
    )
}

@Composable
private fun LiveRowDurationText(ble: BeeBLEManager, accent: Color) {
    val t by ble.telemetry.collectAsState()
    Text(
        text = t.currentSegmentDurationText,
        fontSize = 14.sp,
        fontWeight = FontWeight.SemiBold,
        color = accent,
        style = TextStyle(fontFeatureSettings = "tnum")
    )
}

private const val ROW_WAVEFORM_PITCH_DP = 2.65f
private const val PLAYER_WAVEFORM_PITCH_DP = 2.85f
private const val WAVEFORM_BAR_FILL_RATIO = 0.68f

@Composable
private fun StaticRowWaveformStrip(segment: RecordedSegment, modifier: Modifier = Modifier) {
    val palette = LocalBeePalette.current
    var bins by remember(segment.fileName, segment.fileSizeBytes) {
        mutableStateOf(
            AudioWaveformCache.cached(segment.file, segment.fileSizeBytes)
                ?: FloatArray(AudioWaveformCache.DEFAULT_BIN_COUNT)
        )
    }
    LaunchedEffect(segment.fileName, segment.fileSizeBytes) {
        if (AudioWaveformCache.cached(segment.file, segment.fileSizeBytes) == null) {
            AudioWaveformCache.load(segment.file, segment.fileSizeBytes) { loaded ->
                bins = loaded
            }
        }
    }

    Canvas(modifier = modifier) {
        val targetPitchPx = ROW_WAVEFORM_PITCH_DP.dp.toPx().coerceAtLeast(3f)
        val count = (size.width / targetPitchPx).roundToInt().coerceAtLeast(24)
        val bars = AudioWaveformCache.resampleSmooth(bins, count)
        val step = size.width / count
        val barW = max(1.3.dp.toPx(), step * WAVEFORM_BAR_FILL_RATIO)
        val minDotH = 1.6.dp.toPx()
        val midY = size.height * 0.5f
        for (i in 0 until count) {
            val lvl = bars[i].coerceIn(0f, 1f)
            val h = (minDotH + lvl * (size.height - minDotH)).coerceIn(minDotH, size.height)
            val cx = (i + 0.5f) * step
            val col = if (lvl >= 0.08f) palette.textPrimary.copy(alpha = 0.42f) else palette.textPrimary.copy(alpha = 0.07f)
            drawRoundRect(
                color = col,
                topLeft = Offset(cx - barW * 0.5f, midY - h * 0.5f),
                size = Size(barW, h),
                cornerRadius = CornerRadius(barW * 0.5f, barW * 0.5f)
            )
        }
    }
}

@Composable
private fun ActiveRowWaveformStrip(
    segment: RecordedSegment,
    player: AudioPreviewPlayer,
    modifier: Modifier = Modifier
) {
    val palette = LocalBeePalette.current
    val pos by player.clockPositionSec.collectAsState()
    val dur by player.duration.collectAsState()
    val prog = (pos / max(max(dur, segment.durationSeconds), 0.1)).coerceIn(0.0, 1.0)

    var bins by remember(segment.fileName, segment.fileSizeBytes) {
        mutableStateOf(
            AudioWaveformCache.cached(segment.file, segment.fileSizeBytes)
                ?: FloatArray(AudioWaveformCache.DEFAULT_BIN_COUNT)
        )
    }
    LaunchedEffect(segment.fileName, segment.fileSizeBytes) {
        if (AudioWaveformCache.cached(segment.file, segment.fileSizeBytes) == null) {
            AudioWaveformCache.load(segment.file, segment.fileSizeBytes) { loaded ->
                bins = loaded
            }
        }
    }

    Canvas(modifier = modifier) {
        val targetPitchPx = ROW_WAVEFORM_PITCH_DP.dp.toPx().coerceAtLeast(3f)
        val count = (size.width / targetPitchPx).roundToInt().coerceAtLeast(24)
        val bars = AudioWaveformCache.resampleSmooth(bins, count)
        val step = size.width / count
        val barW = max(1.3.dp.toPx(), step * WAVEFORM_BAR_FILL_RATIO)
        val minDotH = 1.6.dp.toPx()
        val midY = size.height * 0.5f
        for (i in 0 until count) {
            val lvl = bars[i].coerceIn(0f, 1f)
            val h = (minDotH + lvl * (size.height - minDotH)).coerceIn(minDotH, size.height)
            val cx = (i + 0.5f) * step
            val col = when {
                ((i + 1).toDouble() / count) <= prog + 0.004 -> palette.textPrimary.copy(alpha = 0.85f)
                lvl >= 0.08f -> palette.textPrimary.copy(alpha = 0.28f)
                else -> palette.textPrimary.copy(alpha = 0.07f)
            }
            drawRoundRect(
                color = col,
                topLeft = Offset(cx - barW * 0.5f, midY - h * 0.5f),
                size = Size(barW, h),
                cornerRadius = CornerRadius(barW * 0.5f, barW * 0.5f)
            )
        }
    }
}

@Composable
private fun LiveRowWaveformStrip(ble: BeeBLEManager, accent: Color, modifier: Modifier = Modifier) {
    val t by ble.telemetry.collectAsState()
    Canvas(modifier = modifier) {
        val targetPitchPx = ROW_WAVEFORM_PITCH_DP.dp.toPx().coerceAtLeast(3f)
        val count = (size.width / targetPitchPx).roundToInt().coerceAtLeast(24)
        val liveArr = if (t.liveWaveformBars.isEmpty()) FloatArray(count) else t.liveWaveformBars.toFloatArray()
        val bars = AudioWaveformCache.resampleSmooth(liveArr, count)
        val step = size.width / count
        val barW = max(1.3.dp.toPx(), step * WAVEFORM_BAR_FILL_RATIO)
        val minDotH = 1.6.dp.toPx()
        val midY = size.height * 0.5f
        for (i in 0 until count) {
            val lvl = bars[i].coerceIn(0f, 1f)
            val h = (minDotH + lvl * (size.height - minDotH)).coerceIn(minDotH, size.height)
            val cx = (i + 0.5f) * step
            val col = if (lvl >= 0.08f) accent.copy(alpha = 0.78f) else accent.copy(alpha = 0.14f)
            drawRoundRect(
                color = col,
                topLeft = Offset(cx - barW * 0.5f, midY - h * 0.5f),
                size = Size(barW, h),
                cornerRadius = CornerRadius(barW * 0.5f, barW * 0.5f)
            )
        }
    }
}

// MARK: - Floating Frosted Glass Audio Player

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FloatingAudioPlayerCard(
    player: AudioPreviewPlayer,
    segment: RecordedSegment,
    markers: List<SegmentBookmarkMarker>,
    onDeleteMarker: (Long) -> Unit
) {
    val palette = LocalBeePalette.current
    val context = LocalContext.current
    val isPlaying by player.isPlaying.collectAsState()
    val totalDur by player.duration.collectAsState()
    val rate by player.playbackRate.collectAsState()
    val voiceBoost by player.voiceBoostEnabled.collectAsState()
    var speedMenuExpanded by remember { mutableStateOf(false) }
    var deletingMarker by remember { mutableStateOf<SegmentBookmarkMarker?>(null) }

    val total = max(totalDur, 0.1)
    val speedOptions = listOf(1.0f, 1.25f, 1.5f, 2.0f)
    fun formatRate(r: Float) = when (r) {
        1.0f -> "1×"
        2.0f -> "2×"
        else -> "${r}×"
    }

    Surface(
        shape = RoundedCornerShape(22.dp),
        color = palette.cardBackground,
        border = BorderStroke(0.5.dp, palette.hairline),
        shadowElevation = 12.dp,
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            // Header
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                val dayPrefix = if (segment.dateFolder == DayDateHelper.todayKey()) "" else "${DayDateHelper.shortLabel(segment.dateFolder)} · "
                Text(
                    text = "$dayPrefix${segment.formattedTimeOfDay}",
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.textPrimary,
                    style = TextStyle(fontFeatureSettings = "tnum")
                )
                if (segment.isVoiceMemo) {
                    Surface(shape = CircleShape, color = palette.pillBackground) {
                        Text(
                            text = "语音备忘",
                            fontSize = 11.sp,
                            color = palette.textSecondary,
                            modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp)
                        )
                    }
                }
                Spacer(Modifier.weight(1f))
                Surface(
                    shape = CircleShape,
                    color = palette.pillBackground,
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable { player.stop() }
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Close, contentDescription = "关闭", tint = palette.textSecondary, modifier = Modifier.size(15.dp))
                    }
                }
            }

            // Isolated 30fps waveform scrubber
            AudioScrubber(player = player, segment = segment, total = total, markers = markers)

            // Bookmark chips (tap to seek, long-press to delete)
            if (markers.isNotEmpty()) {
                Row(
                    modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    markers.forEach { marker ->
                        Surface(
                            shape = CircleShape,
                            color = palette.markAccent.copy(alpha = 0.14f),
                            modifier = Modifier
                                .clip(CircleShape)
                                .combinedClickable(
                                    onClick = { player.seek(marker.offsetSeconds, autoPlay = true) },
                                    onLongClick = { deletingMarker = marker }
                                )
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp)
                            ) {
                                Icon(Icons.Default.Bookmark, contentDescription = null, tint = palette.markAccent, modifier = Modifier.size(12.dp))
                                Text(
                                    text = marker.wallClockText,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.markAccent,
                                    style = TextStyle(fontFeatureSettings = "tnum")
                                )
                            }
                        }
                    }
                }
            }

            // Transport controls (dead-center transport buttons + left speed/boost pills + right share)
            Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Box {
                            Surface(
                                shape = CircleShape,
                                color = palette.pillBackground,
                                border = BorderStroke(0.5.dp, palette.hairline),
                                modifier = Modifier
                                    .height(28.dp)
                                    .clip(CircleShape)
                                    .clickable { speedMenuExpanded = true }
                            ) {
                                Box(
                                    contentAlignment = Alignment.Center,
                                    modifier = Modifier.padding(horizontal = 10.dp)
                                ) {
                                    Text(
                                        text = formatRate(rate),
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = palette.textPrimary,
                                        style = TextStyle(fontFeatureSettings = "tnum")
                                    )
                                }
                            }
                            DropdownMenu(expanded = speedMenuExpanded, onDismissRequest = { speedMenuExpanded = false }) {
                                speedOptions.forEach { opt ->
                                    DropdownMenuItem(
                                        text = { Text(formatRate(opt)) },
                                        trailingIcon = if (rate == opt) {
                                            { Icon(Icons.Rounded.Check, contentDescription = null, modifier = Modifier.size(16.dp)) }
                                        } else null,
                                        onClick = {
                                            speedMenuExpanded = false
                                            player.setRate(opt)
                                        }
                                    )
                                }
                            }
                        }

                        Surface(
                            shape = CircleShape,
                            color = if (voiceBoost) palette.textPrimary else palette.pillBackground,
                            border = if (voiceBoost) null else BorderStroke(0.5.dp, palette.hairline),
                            modifier = Modifier
                                .height(28.dp)
                                .clip(CircleShape)
                                .clickable { player.toggleVoiceBoost() }
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(3.5.dp),
                                modifier = Modifier.padding(horizontal = 10.dp)
                            ) {
                                Icon(
                                    imageVector = Icons.Default.GraphicEq,
                                    contentDescription = null,
                                    tint = if (voiceBoost) palette.cardBackground else palette.textPrimary,
                                    modifier = Modifier.size(12.dp)
                                )
                                Text(
                                    text = "增强",
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = if (voiceBoost) palette.cardBackground else palette.textPrimary
                                )
                            }
                        }
                    }

                    Spacer(Modifier.weight(1f))

                    IconButton(onClick = { shareFile(context, segment.file) }, modifier = Modifier.size(36.dp)) {
                        Icon(Icons.Default.Share, contentDescription = "分享", tint = palette.textSecondary, modifier = Modifier.size(19.dp))
                    }
                }

                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    IconButton(onClick = { player.skip(-10.0) }, modifier = Modifier.size(40.dp)) {
                        Icon(Icons.Default.Replay10, contentDescription = "后退10秒", tint = palette.textPrimary, modifier = Modifier.size(25.dp))
                    }
                    IconButton(onClick = { player.togglePlayPause() }, modifier = Modifier.size(44.dp)) {
                        Icon(
                            imageVector = if (isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow,
                            contentDescription = if (isPlaying) "暂停" else "播放",
                            tint = palette.textPrimary,
                            modifier = Modifier.size(31.dp)
                        )
                    }
                    IconButton(onClick = { player.skip(10.0) }, modifier = Modifier.size(40.dp)) {
                        Icon(Icons.Default.Forward10, contentDescription = "快进10秒", tint = palette.textPrimary, modifier = Modifier.size(25.dp))
                    }
                }
            }
        }
    }

    deletingMarker?.let { m ->
        AlertDialog(
            onDismissRequest = { deletingMarker = null },
            title = { Text("删除重点标记？") },
            text = { Text("将删除 ${m.wallClockText} 处的重点时间戳。") },
            confirmButton = {
                TextButton(onClick = {
                    onDeleteMarker(m.id)
                    deletingMarker = null
                }) { Text("删除", color = palette.recordAccent) }
            },
            dismissButton = {
                TextButton(onClick = { deletingMarker = null }) { Text("取消") }
            }
        )
    }
}

@Composable
private fun AudioScrubber(
    player: AudioPreviewPlayer,
    segment: RecordedSegment,
    total: Double,
    markers: List<SegmentBookmarkMarker>
) {
    val palette = LocalBeePalette.current
    val haptic = LocalHapticFeedback.current
    val currentPos by player.clockPositionSec.collectAsState()
    val safeTotal = max(total, 0.1)
    val progress = (currentPos / safeTotal).coerceIn(0.0, 1.0)
    var isDragging by remember { mutableStateOf(false) }

    var bars by remember(segment.fileName, segment.fileSizeBytes) {
        mutableStateOf(
            AudioWaveformCache.cached(segment.file, segment.fileSizeBytes)
                ?: FloatArray(AudioWaveformCache.DEFAULT_BIN_COUNT)
        )
    }
    LaunchedEffect(segment.fileName, segment.fileSizeBytes) {
        if (AudioWaveformCache.cached(segment.file, segment.fileSizeBytes) == null) {
            AudioWaveformCache.load(segment.file, segment.fileSizeBytes) { loaded ->
                bars = loaded
            }
        }
    }

    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Canvas(
            modifier = Modifier
                .fillMaxWidth()
                .height(42.dp)
                .pointerInput(safeTotal) {
                    detectTapGestures { offset ->
                        val w = size.width.coerceAtLeast(1)
                        val frac = (offset.x / w.toDouble()).coerceIn(0.0, 1.0)
                        haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        player.onScrubPreview(frac * safeTotal)
                        player.onScrubFinished()
                    }
                }
                .pointerInput(safeTotal) {
                    detectDragGestures(
                        onDragStart = { offset ->
                            isDragging = true
                            val w = size.width.coerceAtLeast(1)
                            val frac = (offset.x / w.toDouble()).coerceIn(0.0, 1.0)
                            haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            player.onScrubPreview(frac * safeTotal)
                        },
                        onDrag = { change, _ ->
                            change.consume()
                            val w = size.width.coerceAtLeast(1)
                            val frac = (change.position.x / w.toDouble()).coerceIn(0.0, 1.0)
                            player.onScrubPreview(frac * safeTotal)
                        },
                        onDragEnd = {
                            isDragging = false
                            player.onScrubFinished()
                        },
                        onDragCancel = {
                            isDragging = false
                            player.onScrubFinished()
                        }
                    )
                }
        ) {
            val targetPitchPx = PLAYER_WAVEFORM_PITCH_DP.dp.toPx().coerceAtLeast(3f)
            val count = (size.width / targetPitchPx).roundToInt().coerceAtLeast(32)
            val drawBars = AudioWaveformCache.resampleSmooth(bars, count)
            val step = size.width / count
            val barW = max(1.4.dp.toPx(), step * WAVEFORM_BAR_FILL_RATIO)
            val minDotH = 1.9.dp.toPx()
            val usableH = (size.height - 4.dp.toPx()).coerceAtLeast(minDotH)
            val midY = size.height * 0.5f

            for (i in 0 until count) {
                val lvl = drawBars[i].coerceIn(0f, 1f)
                val h = (minDotH + lvl * (usableH - minDotH)).coerceIn(minDotH, usableH)
                val cx = (i + 0.5f) * step
                val col = when {
                    ((i + 1).toDouble() / count) <= progress + 0.004 -> palette.textPrimary.copy(alpha = 0.88f)
                    lvl >= 0.08f -> palette.textPrimary.copy(alpha = 0.34f)
                    else -> palette.textPrimary.copy(alpha = 0.07f)
                }
                drawRoundRect(
                    color = col,
                    topLeft = Offset(cx - barW * 0.5f, midY - h * 0.5f),
                    size = Size(barW, h),
                    cornerRadius = CornerRadius(barW * 0.5f, barW * 0.5f)
                )
            }

            // Bookmark highlight ticks + cap dot
            val tickW = 2.2.dp.toPx()
            val dotR = 2.4.dp.toPx()
            for (m in markers) {
                val frac = (m.offsetSeconds / safeTotal).coerceIn(0.0, 1.0).toFloat()
                val mx = frac * size.width
                drawRoundRect(
                    color = palette.markAccent,
                    topLeft = Offset(mx - tickW * 0.5f, 3.dp.toPx()),
                    size = Size(tickW, size.height - 6.dp.toPx()),
                    cornerRadius = CornerRadius(tickW * 0.5f, tickW * 0.5f)
                )
                drawCircle(
                    color = palette.markAccent,
                    radius = dotR,
                    center = Offset(mx, dotR + 0.5.dp.toPx())
                )
            }

            // Crisp playhead needle
            val needleW = if (isDragging) 2.4.dp.toPx() else 1.8.dp.toPx()
            val needleH = if (isDragging) size.height else (size.height - 4.dp.toPx())
            val px = (progress.toFloat() * size.width).coerceIn(needleW, max(needleW, size.width - needleW))
            drawRoundRect(
                color = palette.textPrimary,
                topLeft = Offset(px - needleW * 0.5f, (size.height - needleH) * 0.5f),
                size = Size(needleW, needleH),
                cornerRadius = CornerRadius(needleW * 0.5f, needleW * 0.5f)
            )
        }

        Row(modifier = Modifier.fillMaxWidth()) {
            Text(
                text = AdtsDurationCalculator.formatTime(currentPos),
                fontSize = 11.sp,
                color = palette.textSecondary,
                style = TextStyle(fontFeatureSettings = "tnum")
            )
            Spacer(Modifier.weight(1f))
            Text(
                text = "-${AdtsDurationCalculator.formatTime(max(0.0, safeTotal - currentPos))}",
                fontSize = 11.sp,
                color = palette.textTertiary,
                style = TextStyle(fontFeatureSettings = "tnum")
            )
        }
    }
}
