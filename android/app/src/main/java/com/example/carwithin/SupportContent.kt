package com.example.carwithin

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

private val openSourceProjects = listOf(
    Triple("xmz28/CarWithin", "核心框架（GPL-3.0-or-later）", "https://github.com/xmz28/CarWithin"),
    Triple("zyfzsi/NinebotDash", "主题引擎与素材（GPL-3.0-only）", "https://github.com/zyfzsi/NinebotDash"),
)

@Composable
internal fun SupportContent(coffee: Boolean) {
    val context = LocalContext.current
    val uriHandler = LocalUriHandler.current
    var message by remember { mutableStateOf<String?>(null) }
    var confirmSave by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    fun save() {
        if (saving) return
        saving = true
        scope.launch {
            val success = withContext(Dispatchers.IO) { runCatching { saveWechatImage(context) }.isSuccess }
            saving = false
            message = if (success) "已保存到相册，可在微信「扫一扫」中从相册选择。"
            else "未能保存赞赏码，请检查存储空间后重试。"
        }
    }

    val storagePermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) save() else message = "请在系统应用设置中允许存储权限，然后重试。"
    }
    fun saveWithPermission() {
        if (Build.VERSION.SDK_INT < 29 &&
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
        ) {
            storagePermission.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        } else save()
    }

    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 18.dp),
        verticalArrangement = Arrangement.spacedBy(22.dp),
    ) {
        if (coffee) {
            Group {
                Column(
                    Modifier.padding(horizontal = 18.dp, vertical = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text("感谢你对开发与维护的支持", style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold)
                    Text("赞赏完全自愿，感谢每一份心意。", style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            WechatPaymentCard(
                action = if (saving) "正在保存…" else "保存赞赏码",
                enabled = !saving,
                onClick = ::saveWithPermission,
                onLongClick = { confirmSave = true },
            )
        } else {
            Group {
                SupportDescription("感谢每一位同行者", "NFX car 基于以下开源项目构建，感谢原作者与开源社区的贡献。")
            }
            Group("开源致谢") {
                openSourceProjects.forEachIndexed { index, (name, note, url) ->
                    if (index > 0) HorizontalDivider(Modifier.padding(horizontal = 18.dp))
                    SupportDescription(
                        title = name,
                        detail = note,
                        modifier = Modifier.clickable(role = Role.Button) {
                            if (runCatching { uriHandler.openUri(url) }.isFailure) {
                                message = "无法打开 GitHub"
                            }
                        },
                    )
                }
            }
        }
    }

    if (confirmSave) {
        AlertDialog(
            onDismissRequest = { confirmSave = false },
            title = { Text("保存微信赞赏码") },
            text = { Text("保存到相册后，可在微信「扫一扫」中从相册选择。") },
            confirmButton = { TextButton(onClick = { confirmSave = false; saveWithPermission() }) { Text("保存") } },
            dismissButton = { TextButton(onClick = { confirmSave = false }) { Text("取消") } },
        )
    }
    message?.let { SupportNotice(it) { message = null } }
}

@Composable
private fun SupportDescription(title: String, detail: String, modifier: Modifier = Modifier) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
        Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun SupportNotice(message: String, dismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text("提示") },
        text = { Text(message) },
        confirmButton = { TextButton(onClick = dismiss) { Text("完成") } },
    )
}

@Composable
private fun WechatPaymentCard(
    action: String,
    enabled: Boolean,
    onLongClick: () -> Unit,
    onClick: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val dark = isSystemInDarkTheme()
    Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(25.dp), color = colors.surface) {
        Column(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 14.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("微信赞赏", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center)
            Image(
                painterResource(R.drawable.support_wechat),
                "微信赞赏码",
                Modifier.widthIn(max = 240.dp).fillMaxWidth().aspectRatio(1f).background(Color.White)
                    .combinedClickable(
                        enabled = enabled,
                        role = Role.Button,
                        onClickLabel = action,
                        onLongClickLabel = "确认保存",
                        onLongClick = onLongClick,
                        onClick = onClick,
                    ),
            )
            FilledTonalButton(
                onClick = onClick,
                enabled = enabled,
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                contentPadding = PaddingValues(horizontal = 6.dp, vertical = 8.dp),
                colors = ButtonDefaults.filledTonalButtonColors(
                    containerColor = if (dark) Color(0xFF193B2A) else Color(0xFFDCF0E0),
                    contentColor = if (dark) Color(0xFF8EDAA7) else Color(0xFF21653E),
                ),
            ) {
                Icon(Icons.Outlined.KeyboardArrowDown, null, modifier = Modifier.size(17.dp))
                Spacer(Modifier.width(4.dp))
                Text(action, textAlign = TextAlign.Center)
            }
        }
    }
}

// This drawable is a PNG file. Copy its original bytes to preserve the payment code.
@android.annotation.SuppressLint("ResourceType")
@Suppress("DEPRECATION")
private fun saveWechatImage(context: Context) {
    val name = "NFX-car-WeChat-${System.currentTimeMillis()}.png"
    if (Build.VERSION.SDK_INT < 29) {
        val folder = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "NFX car")
        check(folder.isDirectory || folder.mkdirs())
        val file = File(folder, name)
        try {
            context.resources.openRawResource(R.drawable.support_wechat).use { input ->
                file.outputStream().use { input.copyTo(it) }
            }
            MediaScannerConnection.scanFile(context, arrayOf(file.path), arrayOf("image/png"), null)
        } catch (failure: Exception) {
            file.delete()
            throw failure
        }
        return
    }
    val resolver = context.contentResolver
    val values = ContentValues().apply {
        put(MediaStore.Images.Media.DISPLAY_NAME, name)
        put(MediaStore.Images.Media.MIME_TYPE, "image/png")
        put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/NFX car")
        put(MediaStore.Images.Media.IS_PENDING, 1)
    }
    val item = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
    try {
        checkNotNull(resolver.openOutputStream(item)).use { output ->
            context.resources.openRawResource(R.drawable.support_wechat).use { it.copyTo(output) }
        }
        values.clear()
        values.put(MediaStore.Images.Media.IS_PENDING, 0)
        check(resolver.update(item, values, null, null) == 1)
    } catch (failure: Exception) {
        resolver.delete(item, null, null)
        throw failure
    }
}
