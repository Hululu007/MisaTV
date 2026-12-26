package com.kniephos.kniephos

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.widget.Toast
import java.io.File

/** TV 兼容安装。只接收本应用更新，保留系统权限和用户确认步骤。 */
class TvUpdateInstaller : BroadcastReceiver() {
    companion object {
        fun commit(context: Context, apk: File) {
            require(apk.canonicalFile.parentFile == File(context.cacheDir, "updates").canonicalFile)
            val installer = context.packageManager.packageInstaller
            val params = PackageInstaller.SessionParams(
                PackageInstaller.SessionParams.MODE_FULL_INSTALL,
            ).apply {
                setAppPackageName(context.packageName)
                setSize(apk.length())
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
                }
            }
            val id = installer.createSession(params)
            try {
                installer.openSession(id).use { session ->
                    session.openWrite("base.apk", 0, apk.length()).use { out ->
                        apk.inputStream().use { it.copyTo(out) }
                        session.fsync(out)
                    }
                    // 系统要回填安装状态和确认 Intent，使用显式、非导出的接收器。
                    val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        PendingIntent.FLAG_MUTABLE
                    } else 0
                    val callback = PendingIntent.getBroadcast(
                        context,
                        id,
                        Intent(context, TvUpdateInstaller::class.java),
                        PendingIntent.FLAG_UPDATE_CURRENT or mutable,
                    )
                    session.commit(callback.intentSender)
                }
            } catch (e: Exception) {
                runCatching { installer.abandonSession(id) }
                throw e
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val message = when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                if (confirm != null) {
                    try {
                        context.startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        return
                    } catch (_: Exception) {
                        // 安装器不可用时不让未确认的会话继续占用电视空间。
                    }
                }
                val id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
                if (id >= 0) runCatching { context.packageManager.packageInstaller.abandonSession(id) }
                "无法打开系统安装确认，请检查电视的安装权限"
            }
            PackageInstaller.STATUS_SUCCESS, PackageInstaller.STATUS_FAILURE_ABORTED -> return
            PackageInstaller.STATUS_FAILURE_BLOCKED -> "系统禁止安装，请在设置中允许 MisaTV 安装应用"
            PackageInstaller.STATUS_FAILURE_STORAGE -> "电视存储空间不足，请清理后重试"
            PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> "安装包与电视系统或处理器不兼容"
            PackageInstaller.STATUS_FAILURE_CONFLICT -> "安装包与现有版本冲突，请核对签名及版本"
            PackageInstaller.STATUS_FAILURE_INVALID -> "安装包无效，请重新下载"
            else -> "更新失败，请检查电视的安装权限和安装包版本"
        }
        Toast.makeText(context, message, Toast.LENGTH_LONG).show()
    }
}
