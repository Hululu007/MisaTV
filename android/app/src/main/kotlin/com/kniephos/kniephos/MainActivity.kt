package com.kniephos.kniephos

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.Settings
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val SLEEP_CHANNEL = "com.kniephos.kniephos/sleep_inhibitor"
        private const val UPDATE_CHANNEL = "com.kniephos.kniephos/update_install"
        private const val IMPORT_CHANNEL = "com.kniephos.kniephos/file_import"
        private const val WIFI_CHANNEL = "com.kniephos.kniephos/wifi"
        private const val OPEN_DOCUMENT_TREE_REQUEST = 0x4B4E
        private const val MAX_IMPORT_ENTRIES = 20_000
        private const val MAX_IMPORT_FILE_BYTES = 256L * 1024 * 1024
        private const val MAX_IMPORT_TOTAL_BYTES = 1024L * 1024 * 1024
        private const val MIN_FREE_IMPORT_BYTES = 1024L * 1024
        @Volatile
        private var spiderGuardInstalled = false
    }

    private data class ImportDocument(
        val documentId: String,
        val displayName: String,
        val mimeType: String,
    )

    private data class ImportBudget(var entries: Int = 0, var bytes: Long = 0)

    private val importExecutor = Executors.newSingleThreadExecutor()
    private val tvBackups = TvBackupDownloads(this, importExecutor)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var restoreVideoRotation: Runnable? = null

    // Flutter 已经按竖屏显示了上一页。系统恢复方向时，避免再次旋转这张画面。
    // 跳切仅对全屏窗口生效，只在本次切换期间使用，之后还原原有窗口属性。
    @Suppress("DEPRECATION")
    private fun prepareVideoRotation() {
        restoreVideoRotation?.let {
            mainHandler.removeCallbacks(it)
            it.run()
        }
        val fullscreen = WindowManager.LayoutParams.FLAG_FULLSCREEN
        val previous = window.attributes.rotationAnimation
        val wasFullscreen = (window.attributes.flags and fullscreen) != 0
        window.attributes = window.attributes.apply {
            rotationAnimation = WindowManager.LayoutParams.ROTATION_ANIMATION_JUMPCUT
            flags = flags or fullscreen
        }
        val restore = Runnable {
            restoreVideoRotation = null
            if (!isDestroyed) {
                window.attributes = window.attributes.apply {
                    rotationAnimation = previous
                    if (!wasFullscreen) flags = flags and fullscreen.inv()
                }
            }
        }
        restoreVideoRotation = restore
        mainHandler.postDelayed(restore, 700L)
    }

    private var pendingDirectoryImport: MethodChannel.Result? = null

    /// 局域网设备发现用的组播锁：安卓 Wi-Fi 省电会过滤广播 / 组播 UDP，
    /// 不持有这个锁时别的设备发来的发现探测经常收不到。
    ///
    /// 类型只能写 Any? 并用反射调用：compileSdk 36（Flutter 3.47 默认）里
    /// 已经取不到 newMulticastLock 与 MulticastLock，直接引用会让 CI 的
    /// Kotlin 编译整体失败。反射在仍提供该 API 的设备上照常工作；取不到时
    /// 抛异常，由 Dart 侧记一条警告——功能降级，不影响启动。
    private var multicastLock: Any? = null

    private fun acquireMulticastLock(): Boolean {
        val wifi = applicationContext
            .getSystemService(Context.WIFI_SERVICE) as WifiManager
        val lock = multicastLock ?: wifi.javaClass
            .getMethod("newMulticastLock", String::class.java)
            .invoke(wifi, "MisaTVLanDiscovery")
            .also {
                it.javaClass
                    .getMethod("setReferenceCounted", Boolean::class.javaPrimitiveType)
                    .invoke(it, false)
            }
        val held = lock.javaClass.getMethod("isHeld").invoke(lock) as Boolean
        if (!held) lock.javaClass.getMethod("acquire").invoke(lock)
        multicastLock = lock
        return true
    }

    private fun releaseMulticastLock() {
        val lock = multicastLock ?: return
        val held = lock.javaClass.getMethod("isHeld").invoke(lock) as Boolean
        if (held) lock.javaClass.getMethod("release").invoke(lock)
        multicastLock = null
    }

    private fun installSpiderThreadCrashGuard() {
        if (spiderGuardInstalled) return
        spiderGuardInstalled = true
        val prev = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            val isMain = thread == Looper.getMainLooper().thread
            val isSpiderThread = !isMain && (
                thread.contextClassLoader?.javaClass?.name?.contains("SpiderDexClassLoader") == true ||
                throwable.stackTrace.any { frame ->
                    val cls = frame.className
                    cls.startsWith("com.github.catvod.") ||
                        cls.contains("SpiderDexClassLoader") ||
                        cls.contains("SpiderHostPlugin")
                }
            )
            if (isSpiderThread) {
                Log.e("MisaTV", "Intercepted uncaught spider thread crash on ${thread.name}", throwable)
            } else {
                prev?.uncaughtException(thread, throwable)
            }
        }
    }

    // 仅取本应用主进程的最近一次退出摘要，不读取转储、命令行或系统日志。
    private fun previousProcessExit(): Map<String, Any>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val manager = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val entry = manager.getHistoricalProcessExitReasons(packageName, 0, 10)
            .firstOrNull { it.processName == applicationInfo.processName } ?: return null
        val reason = when (entry.reason) {
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "native_crash"
            ApplicationExitInfo.REASON_CRASH -> "java_crash"
            ApplicationExitInfo.REASON_ANR -> "anr"
            ApplicationExitInfo.REASON_LOW_MEMORY -> "low_memory"
            ApplicationExitInfo.REASON_SIGNALED -> "signal"
            ApplicationExitInfo.REASON_EXIT_SELF -> "self_exit"
            ApplicationExitInfo.REASON_USER_REQUESTED -> "user_requested"
            else -> "other_${entry.reason}"
        }
        return mapOf("time" to entry.timestamp, "reason" to reason, "status" to entry.status)
    }

    private fun exportLogFileToDownloads(srcPath: String, displayName: String): String {
        val src = File(srcPath)
        if (!src.exists() || !src.isFile) {
            throw IllegalArgumentException("日志文件不存在：$srcPath")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val mimeType = when {
                displayName.endsWith(".json", ignoreCase = true) -> "application/json"
                displayName.endsWith(".m3u", ignoreCase = true) ||
                    displayName.endsWith(".m3u8", ignoreCase = true) -> "audio/x-mpegurl"
                else -> "text/plain"
            }
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, displayName)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/MisaTV")
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法创建下载目录文件")
            contentResolver.openOutputStream(uri)?.use { out ->
                src.inputStream().use { input -> input.copyTo(out) }
            } ?: throw IllegalStateException("无法写入目标文件")
            return "Download/MisaTV/$displayName"
        } else {
            val dir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
            val outDir = File(dir, "MisaTV").apply { mkdirs() }
            val dst = File(outDir, displayName)
            src.copyTo(dst, overwrite = true)
            return dst.absolutePath
        }
    }

    /// 把日志文件交给系统分享面板，由用户自己选用哪个应用发出去。
    ///
    /// 先拷到 `cacheDir/share/` 再走 FileProvider：日志落在应用支持目录里，不同 ROM
    /// 上它的实际位置（filesDir / 外部 files）并不一致，拷到 cache 最稳，也不必把内部
    /// 路径直接暴露给接收方。拷贝在主线程做（单文件 ≤ 8 MB，用户刚点过按钮）。
    private fun shareLogFile(srcPath: String, displayName: String): String {
        val src = File(srcPath)
        if (!src.exists() || !src.isFile) {
            throw IllegalArgumentException("日志文件不存在：$srcPath")
        }
        val safeName = displayName
            .replace(Regex("[\\\\/\\u0000-\\u001F]"), "_")
            .ifEmpty { "misatv.log" }
        val dir = File(cacheDir, "share").apply { mkdirs() }
        val dst = File(dir, safeName)
        src.copyTo(dst, overwrite = true)
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.update_fileprovider",
            dst,
        )
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, safeName)
            putExtra(Intent.EXTRA_TITLE, safeName)
            clipData = ClipData.newRawUri(safeName, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(send, "发送日志").apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            startActivity(chooser)
        } catch (t: Throwable) {
            throw IllegalStateException("没有可用的分享应用", t)
        }
        return dst.absolutePath
    }

    private fun installApk(
        path: String,
        afterPermission: Boolean,
        compatibility: Boolean,
        result: MethodChannel.Result,
    ) {
        val source = File(path)
        if (!source.exists() || !source.isFile) {
            throw IllegalArgumentException("更新包不存在：$path")
        }
        if (!source.extension.equals("apk", ignoreCase = true)) {
            throw IllegalArgumentException("更新包不是 APK 文件")
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            if (afterPermission) return result.success("permission_required")
            val settings = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName"),
            )
            try {
                startActivity(settings)
            } catch (_: Throwable) {
                try {
                    startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS))
                } catch (_: Exception) {
                    throw IllegalStateException("请在电视系统设置中允许 MisaTV 安装未知应用，再返回重试")
                }
            }
            return result.success("permission_required")
        }

        if (compatibility && packageName.endsWith(".tv")) {
            // 有些电视的原厂文件安装器不能读取 content://，使用系统安装会话替代。
            val app = applicationContext
            importExecutor.execute {
                try {
                    TvUpdateInstaller.commit(app, source)
                    result.success("opened")
                } catch (e: Exception) {
                    Log.w("MisaTV", "TV update session failed", e)
                    result.error("INSTALL_FAILED", "兼容安装失败，请检查剩余空间、系统安装权限和安装包版本", null)
                }
            }
            return
        }

        // 直接共享下载目录 / 应用目录里的原 APK，避免在主线程复制大文件。
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.update_fileprovider",
            source,
        )

        if (packageName.endsWith(".tv")) {
            // 部分电视只响应专用安装 Intent，另一些只接受带 APK 类型的 VIEW。
            @Suppress("DEPRECATION")
            val install = Intent(Intent.ACTION_INSTALL_PACKAGE, uri)
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(
                uri, "application/vnd.android.package-archive"
            )
            for (candidate in listOf(install, view)) {
                candidate.clipData = ClipData.newRawUri("MisaTV", uri)
                candidate.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                try {
                    startActivity(candidate)
                    return result.success("opened")
                } catch (_: android.content.ActivityNotFoundException) {
                    continue
                } catch (_: SecurityException) {
                    continue
                }
            }
            throw IllegalStateException("电视无法启动安装器，请选择「兼容安装」或检查系统安装权限")
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            startActivity(intent)
        } catch (t: Throwable) {
            throw IllegalStateException("找不到可用的安卓安装器", t)
        }
        result.success("opened")
    }

    /// 通过 SAF 选择并递归复制目录。只使用系统授予的 Uri 读取权限，不依赖
    /// MANAGE_EXTERNAL_STORAGE，因此主存储、SD 卡和第三方文档提供器都可导入。
    private fun startDirectoryImport(parentPath: String?, result: MethodChannel.Result) {
        if (pendingDirectoryImport != null) {
            result.error("IMPORT_BUSY", "已有本地目录导入正在进行", null)
            return
        }
        try {
            val managedRoot = File(filesDir, "local_pkgs").canonicalFile
            if (parentPath != null && File(parentPath).canonicalFile != managedRoot) {
                result.error("IMPORT_PATH_INVALID", "本地包托管目录无效", null)
                return
            }
            managedRoot.mkdirs()
            pendingDirectoryImport = result
            startActivityForResult(
                Intent(Intent.ACTION_OPEN_DOCUMENT_TREE),
                OPEN_DOCUMENT_TREE_REQUEST,
            )
        } catch (t: Throwable) {
            pendingDirectoryImport = null
            result.error("IMPORT_FAILED", t.message ?: "无法打开目录选择器", null)
        }
    }

    private fun readImportDocuments(uri: Uri, budget: ImportBudget): List<ImportDocument> {
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        val documents = mutableListOf<ImportDocument>()
        contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_MIME_TYPE)
            while (cursor.moveToNext()) {
                budget.entries++
                if (budget.entries > MAX_IMPORT_ENTRIES) {
                    throw IOException("本地包文件数量过多（最多 $MAX_IMPORT_ENTRIES 项）")
                }
                documents.add(
                    ImportDocument(
                        documentId = cursor.getString(idColumn),
                        displayName = cursor.getString(nameColumn) ?: "unnamed",
                        mimeType = cursor.getString(mimeColumn) ?: "application/octet-stream",
                    ),
                )
            }
        } ?: throw IOException("目录提供器没有返回可读取的文件列表")
        return documents
    }

    /// 只清理应用私有托管目录的名称；包内文件/目录必须保持原名，否则 JSON 中
    /// 的相对引用会失效。安卓 ext4 允许冒号、问号等字符，不能按 Windows 规则改名。
    private fun safeImportName(name: String): String {
        val cleaned = name
            .replace(Regex("[\\\\/\\u0000-\\u001F]"), "_")
            .trim()
            .trimEnd('.')
        return when {
            cleaned.isEmpty() -> "unnamed"
            cleaned == "." || cleaned == ".." -> "unnamed"
            else -> cleaned
        }
    }

    private fun validateImportName(name: String): String {
        if (
            name.isEmpty() ||
            name == "." ||
            name == ".." ||
            name.contains('/') ||
            name.contains('\u0000') ||
            name.any { Character.isISOControl(it) } ||
            name.toByteArray(Charsets.UTF_8).size > 255
        ) {
            throw IOException("本地包包含无法保持原名的文件或目录")
        }
        return name
    }

    private fun importChild(parent: File, importRoot: File, name: String): File {
        val candidate = File(parent, validateImportName(name))
        if (candidate.exists()) {
            throw IOException("本地包包含同名文件或目录，无法保持相对路径")
        }
        val rootPath = importRoot.canonicalPath + File.separator
        if (!candidate.canonicalPath.startsWith(rootPath)) {
            throw IOException("本地包包含不安全的文件路径")
        }
        return candidate
    }

    private fun copyImportFile(
        uri: Uri,
        destination: File,
        budget: ImportBudget,
    ) {
        val input = contentResolver.openInputStream(uri)
            ?: throw IOException("无法读取文件：${destination.name}")
        val parent = destination.parentFile ?: throw IOException("无法创建本地包文件")
        val buffer = ByteArray(64 * 1024)
        var copiedBytes = 0L
        input.use { source ->
            FileOutputStream(destination).use { output ->
                while (true) {
                    val count = source.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    copiedBytes += count
                    val nextTotal = budget.bytes + count
                    if (copiedBytes > MAX_IMPORT_FILE_BYTES || nextTotal > MAX_IMPORT_TOTAL_BYTES) {
                        throw IOException("本地包超过导入大小限制")
                    }
                    // 在写入每块数据前预留空间，避免异常提供器或超大文件占满应用私有存储。
                    if (parent.usableSpace < count.toLong() + MIN_FREE_IMPORT_BYTES) {
                        throw IOException("设备存储空间不足")
                    }
                    output.write(buffer, 0, count)
                    budget.bytes = nextTotal
                }
            }
        }
    }

    private fun copyImportChildren(
        treeUri: Uri,
        parentId: String,
        destination: File,
        importRoot: File,
        visitedDirectories: MutableSet<String>,
        depth: Int,
        budget: ImportBudget,
    ) {
        if (depth > 64) throw IOException("本地包目录层级过深")
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
        for (document in readImportDocuments(childrenUri, budget)) {
            val documentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, document.documentId)
            if (document.mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                if (!visitedDirectories.add(document.documentId)) {
                    throw IOException("本地包目录包含循环引用")
                }
                val child = importChild(destination, importRoot, document.displayName)
                if (!child.mkdirs() && !child.isDirectory) {
                    throw IOException("无法创建目录：${child.name}")
                }
                copyImportChildren(
                    treeUri,
                    document.documentId,
                    child,
                    importRoot,
                    visitedDirectories,
                    depth + 1,
                    budget,
                )
            } else {
                val child = importChild(destination, importRoot, document.displayName)
                copyImportFile(documentUri, child, budget)
            }
        }
    }

    private fun copyDocumentTree(treeUri: Uri): String {
        val treeId = DocumentsContract.getTreeDocumentId(treeUri)
        val rootUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeId)
        val budget = ImportBudget()
        val rootName = readImportDocuments(rootUri, budget).firstOrNull()?.displayName ?: "local_pkg"
        val managedRoot = File(filesDir, "local_pkgs").apply { mkdirs() }
        val target = File(
            managedRoot,
            // 显示名可能接近文件系统 255 字节上限；预留时间戳与随机后缀，避免长目录名导入失败。
            "${safeImportName(rootName).take(48)}_${System.currentTimeMillis()}_${UUID.randomUUID().toString().take(8)}",
        )
        val managedPath = managedRoot.canonicalPath + File.separator
        if (!target.canonicalPath.startsWith(managedPath) || !target.mkdirs()) {
            throw IOException("无法创建本地包托管目录")
        }
        try {
            copyImportChildren(
                treeUri,
                treeId,
                target,
                target,
                mutableSetOf(treeId),
                0,
                budget,
            )
            return target.absolutePath
        } catch (t: Throwable) {
            target.deleteRecursively()
            throw t
        }
    }

    private fun safeImportErrorMessage(t: Throwable): String {
        val raw = t.message ?: return "无法导入本地目录"
        // 文档提供器的异常可能带 content://，远程文件提供器也可能带签名 URL；
        // 不把 Uri 查询参数或 userInfo 透传到 Dart 异常与界面。
        val redacted = raw.replace(Regex("(?i)\\b(?:content|https?|file)://\\S+"), "[地址已隐藏]")
        return redacted.take(300)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (tvBackups.onPermissionResult(requestCode, grantResults)) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != OPEN_DOCUMENT_TREE_REQUEST) return
        val pending = pendingDirectoryImport ?: return
        pendingDirectoryImport = null
        val treeUri = data?.data
        if (resultCode != RESULT_OK || treeUri == null) {
            pending.success(null)
            return
        }
        // 内容会立即复制到应用私有目录，不需要永久保留文档 Uri 授权；避免长期
        // 积累持久化授权并触发系统的每应用授权数量上限。
        importExecutor.execute {
            try {
                val path = copyDocumentTree(treeUri)
                mainHandler.post { pending.success(path) }
            } catch (t: Throwable) {
                val message = safeImportErrorMessage(t)
                mainHandler.post { pending.error("IMPORT_FAILED", message, null) }
            }
        }
    }

    override fun onPostCreate(savedInstanceState: Bundle?) {
        super.onPostCreate(savedInstanceState)
        // 猫源 JAR 会直接往 android.R.id.content 添加推广跑马灯；保留其挂载路径，
        // 仅在绘制前按明确广告语义隐藏，避免误伤 Flutter 内的正常订阅/直播名称。
        AdViewFilter.install(this)
    }

    override fun onDestroy() {
        restoreVideoRotation?.let { mainHandler.removeCallbacks(it) }
        restoreVideoRotation = null
        pendingDirectoryImport = null
        tvBackups.cancelPending()
        importExecutor.shutdownNow()
        try {
            releaseMulticastLock()
        } catch (_: Throwable) {
            // 释放失败随系统回收。
        }
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        installSpiderThreadCrashGuard()
        // wex / *Guard 加固壳的 Init.init(Application) 必须拿到真实的 Application。
        // FlutterPluginBinding.applicationContext 在部分机型上是 ContextImpl 而不是
        // Application，插件里再怎么剥 ContextWrapper 都取不到，所以这里从 Activity
        // 直接绑定一次 (getApplication()) 是框架保证的 Application 实例)。
        SpiderHostPlugin.bindApplication(application)
        TvBusPlugin.bindApplication(application)
        super.configureFlutterEngine(flutterEngine)
        // 手动注册安卓原生 jar/DEX 蜘蛛运行器 (dex2jar + unidbg 的安卓等价实现)。
        // 该插件是本地代码 (未走 pub 插件自动注册)，故在此显式添加。
        flutterEngine.plugins.add(SpiderHostPlugin())

        // .py 蜘蛛的 CPython 运行时（Chaquopy，随 APK 内置）。
        flutterEngine.plugins.add(PythonHostPlugin())
        // 普通 Android 版的 Node 猫源运行时（仅 full flavor 打包原生库）。
        flutterEngine.plugins.add(NodeHostPlugin())
        // TVBus（Go P2P 直播）宿主：Java 包装随包，Go .so 由直播源按需下载。
        flutterEngine.plugins.add(TvBusPlugin())
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TvBackupDownloads.CHANNEL)
            .setMethodCallHandler(tvBackups)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SLEEP_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepScreenOn" -> {
                        val enabled = (call.arguments as? Boolean) ?: false
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(null)
                    }
                    "videoDisplayRotation" -> {
                        @Suppress("DEPRECATION")
                        result.success(windowManager.defaultDisplay.rotation)
                    }
                    "prepareVideoRotation" -> {
                        prepareVideoRotation()
                        result.success(null)
                    }
                    "awaitVideoSurfaceDisposal" -> {
                        // Flutter 已在卸载帧发出 platform_views.dispose。和平台视图
                        // 一样在主线程处理，再排到队尾，等原生 Surface 回调退出。
                        mainHandler.post { result.success(null) }
                    }
                    "previousProcessExit" -> {
                        result.success(runCatching { previousProcessExit() }.getOrNull())
                    }
                    "exportLogFile" -> {
                        val path = call.argument<String>("path") ?: ""
                        val name = call.argument<String>("name") ?: "misatv.log"
                        try {
                            val saved = exportLogFileToDownloads(path, name)
                            result.success(saved)
                        } catch (t: Throwable) {
                            result.error("EXPORT_FAILED", t.message ?: t.toString(), null)
                        }
                    }
                    "shareLogFile" -> {
                        val path = call.argument<String>("path") ?: ""
                        val name = call.argument<String>("name") ?: "misatv.log"
                        try {
                            shareLogFile(path, name)
                            result.success(true)
                        } catch (t: Throwable) {
                            result.error("SHARE_FAILED", t.message ?: t.toString(), null)
                        }
                    }
                    "getScreenBrightness" -> {
                        val current = window.attributes.screenBrightness
                        val brightness = if (current >= 0f) {
                            current.toDouble()
                        } else {
                            try {
                                val raw = Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, 128)
                                (raw.coerceIn(0, 255) / 255.0)
                            } catch (_: Throwable) {
                                0.5
                            }
                        }
                        result.success(brightness.coerceIn(0.0, 1.0))
                    }
                    "setScreenBrightness" -> {
                        val value = (call.arguments as? Number)?.toFloat() ?: -1f
                        runOnUiThread {
                            val lp = window.attributes
                            lp.screenBrightness = if (value < 0f) {
                                WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                            } else {
                                value.coerceIn(0.0f, 1.0f)
                            }
                            window.attributes = lp
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, IMPORT_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "pickDirectory") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                startDirectoryImport(call.argument<String>("parentPath"), result)
            }

        // 局域网设备发现：持有 / 释放组播锁（见 Dart 侧 _WifiMulticastLock）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WIFI_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquireMulticastLock" -> {
                        try {
                            result.success(acquireMulticastLock())
                        } catch (t: Throwable) {
                            result.error(
                                "MULTICAST_LOCK_FAILED",
                                t.message ?: t.toString(),
                                null,
                            )
                        }
                    }
                    "releaseMulticastLock" -> {
                        try {
                            releaseMulticastLock()
                            result.success(true)
                        } catch (t: Throwable) {
                            result.error(
                                "MULTICAST_LOCK_FAILED",
                                t.message ?: t.toString(),
                                null,
                            )
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path") ?: ""
                try {
                    installApk(
                        path,
                        call.argument<Boolean>("afterPermission") == true,
                        call.argument<Boolean>("compatibility") == true,
                        result,
                    )
                } catch (t: Throwable) {
                    result.error("INSTALL_FAILED", t.message ?: t.toString(), null)
                }
            }

    }
}
