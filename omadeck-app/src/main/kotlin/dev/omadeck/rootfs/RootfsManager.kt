package dev.omadeck.rootfs

import android.content.Context
import android.util.Log
import androidx.lifecycle.LiveData
import androidx.lifecycle.MutableLiveData
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException

/**
 * Unified rootfs manager for omadeck (home + gaming mode).
 * Simplified version for initial compilation - uses basic implementations.
 */
class RootfsManager(
    private val context: Context,
    private val scope: CoroutineScope,
) {
    private val nativeDir = File(context.applicationInfo.nativeLibraryDir)
    val filesDir: File = context.filesDir
    val rootfsDir = File(filesDir, "omadeck-rootfs")
    val tmpDir = File(filesDir, "tmp")
    val runtimeDir = File(filesDir, "xdg")
    val waylandSocket = File(runtimeDir, "wayland-0")
    val keymapFile = File(filesDir, "keymap.xkb")

    val homeDir = File(rootfsDir, "root")
    val applicationsDir = File(homeDir, ".local/share/applications")
    val launcherConfigDir = File(homeDir, ".config/omalauncher")
    val omarchyConfigDir = File(homeDir, ".config/omarchy")
    val droiddeckConfigDir = File(homeDir, ".config/droiddeck")

    private val sysDir = File(filesDir, "sys")

    // Graphics environment (software vs hardware)
    @Volatile var graphicsEnv: List<String> = SOFTWARE_ENV

    private val prefs = context.getSharedPreferences("omadeck", Context.MODE_PRIVATE)

    var cpuPinning by mutableStateOf(prefs.getBoolean(CPU_PINNING, true))
        private set

    fun changeCpuPinning(on: Boolean) {
        cpuPinning = on
        prefs.edit().putBoolean(CPU_PINNING, on).apply()
    }

    // Mode: HOME (widgets, launcher) or GAMING (Steam, gamescope)
    enum class Mode { HOME, GAMING }
    @Volatile var currentMode = Mode.HOME

    fun setMode(mode: Mode) {
        currentMode = mode
        graphicsEnv = when (mode) {
            Mode.HOME -> SOFTWARE_ENV
            Mode.GAMING -> HARDWARE_ENV
        }
    }

    // Native libraries
    private val prootBinary = File(nativeDir, "libproot.so")
    private val prootLoader = File(nativeDir, "libproot-loader.so")
    private val fastLaneSource = File(nativeDir, "libfastpath.so")
    private val fastLane = File(rootfsDir, "usr/local/lib/libfastpath.so")

    private val linkStore = File(rootfsDir, "var/lib/proot/l2s")

    // Bind mounts - unified for both modes
    private val dataBinds = listOf(
        "/root/.local/share/omarchy" to File(filesDir, "omarchy"),
        "/root/.config/omalauncher/widgets" to File(filesDir, "widgets"),
        "/root/.config/omalauncher/style" to File(filesDir, "style"),
        "/root/.config/omalauncher/home" to File(filesDir, "home"),
        "/root/.config/omarchy/themes" to File(filesDir, "themes"),
        "/root/.config/omarchy/backgrounds" to File(filesDir, "backgrounds"),
        "/root/.config/droiddeck" to File(filesDir, "droiddeck"),
        "/root/.local/share/flatpak" to File(filesDir, "flatpak"),
        "/var/lib/flatpak" to File(filesDir, "flatpak-system"),
    )

    private val fixedBinds = listOf(
        "/tmp" to tmpDir,
        "/dev/shm" to tmpDir,
        "/run/user/0" to runtimeDir,
    ) + dataBinds

    // Simple storage binds (phone storage not implemented yet)
    private val storageBinds = emptyList<Pair<String, File>>()

    private val binds = fixedBinds + storageBinds

    // Android CJK font
    private val cjkFont = File("/system/fonts/NotoSansCJK-Regular.ttc")
    private val guestCjkFont = "/usr/share/fonts/android/NotoSansCJK-Regular.ttc"

    private val visible by lazy { (listOf(rootfsDir) + binds.map { it.second }).map { it.canonicalFile } }

    fun guestVisible(real: File) = visible.any { real.startsWith(it) }

    fun hostFile(guestPath: String): File {
        if (guestPath == guestCjkFont && cjkFont.isFile) return cjkFont
        for ((guest, host) in binds) {
            if (guestPath == guest || guestPath.startsWith("$guest/")) {
                return File(host, guestPath.removePrefix(guest).removePrefix("/"))
            }
        }
        return File(rootfsDir, guestPath.removePrefix("/"))
    }

    fun guestFile(guestPath: String): File? = runCatching { hostFile(guestPath) }.getOrNull()

    fun guestPath(host: File): String? {
        for ((guest, dir) in binds) {
            if (host.startsWith(dir)) return (guest + "/" + host.relativeTo(dir).path).trimEnd('/')
        }
        return if (host.startsWith(rootfsDir)) "/" + host.relativeTo(rootfsDir).path else null
    }

    /** Initialize rootfs: prepare directories */
    fun prepare() {
        discardTmp()
        deleteTree(runtimeDir)
        runtimeDir.mkdirs()

        for ((guest, host) in dataBinds) {
            host.mkdirs()
            if (rootfsDir.isDirectory) File(rootfsDir, guest.removePrefix("/")).mkdirs()
        }

        if (rootfsDir.isDirectory) {
            val storageMount = File(rootfsDir, "mnt/sdcard")
            storageMount.mkdirs()
        }

        // CJK font stand-in
        if (rootfsDir.isDirectory) {
            val stub = File(rootfsDir, guestCjkFont.removePrefix("/"))
            if (cjkFont.isFile) {
                stub.parentFile?.mkdirs()
                stub.createNewFile()
            } else {
                stub.delete()
            }
        }

        for (sub in listOf("devices/system/cpu", "class", "block", "bus", "dev", "fs", "kernel")) {
            File(sysDir, sub).mkdirs()
        }

        // Remove empty bwrap stand-in if present
        File(rootfsDir, "usr/bin/bwrap").takeIf { it.isFile && it.length() == 0L }?.delete()
        File(filesDir, "bwrap-shim").delete()

        // Ensure omadeck-update is available
        ensureUpdateTool()
    }

    private fun discardTmp() {
        val discardedTmp = File(filesDir, "tmp-discarded")
        discardedTmp.mkdirs()
        if (tmpDir.exists() && !tmpDir.renameTo(File(discardedTmp, System.nanoTime().toString()))) {
            deleteTree(tmpDir)
        }
        tmpDir.mkdirs()
        scope.launch(Dispatchers.IO) {
            runCatching { deleteTree(discardedTmp) }.onFailure { Log.w("rootfs", "old /tmp", it) }
        }
    }

    /** Ensure omadeck-update tool is available in rootfs */
    private fun ensureUpdateTool() {
        val updateTool = File(rootfsDir, "usr/local/bin/omadeck-update")
        if (!updateTool.isFile) {
            Log.w("rootfs", "omadeck-update not found in rootfs - updates won't work")
        }
    }

    /** Build proot command for executing a script in the guest */
    private fun command(
        script: String,
        keepChildren: Boolean,
        fakeRoot: Boolean = false,
    ): List<String> {
        val cmd = mutableListOf<String>()

        // proot binary
        cmd.add(prootBinary.path)

        if (!keepChildren) cmd.add("--kill-on-exit")

        // Link handling
        cmd.add("--link2symlink")
        cmd.add("-0")  // Run as root in guest

        // Rootfs
        cmd.add("-r")
        cmd.add(rootfsDir.path)

        // System binds
        cmd.add("-b")
        cmd.add("/dev")
        cmd.add("-b")
        cmd.add("/proc")
        cmd.add("-b")
        cmd.add("${sysDir.path}:/sys")
        cmd.add("-b")
        cmd.add("/sys/devices/system/cpu")

        // CJK font
        if (cjkFont.isFile) {
            cmd.add("-b")
            cmd.add("${cjkFont.path}:$guestCjkFont")
        }

        // Data binds
        binds.forEach { (guest, host) ->
            cmd.add("-b")
            cmd.add("${host.path}:$guest")
        }

        // Working directory
        cmd.add("-w")
        cmd.add("/root")

        // Environment
        cmd.addAll(listOf(
            "/usr/bin/env", "-i",
            "HOME=/root",
            "USER=root",
            "LANG=C.UTF-8",
            "TZ=${java.util.TimeZone.getDefault().id}",
            "TERM=xterm-256color",
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin:/root/.local/bin:/root/.local/share/mise/shims",
            "MISE_NPM_PACKAGE_MANAGER=npm",
            "DISABLE_AUTOUPDATER=1",
            "OPENCODE_DISABLE_AUTOUPDATE=1",
            "GROK_DISABLE_AUTOUPDATER=1",
            "BROWSER=xdg-open",
            "EDITOR=\$EDIT_COMMAND",
            "VISUAL=\$EDIT_COMMAND",
            "XDG_RUNTIME_DIR=/run/user/0",
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus",
            "WAYLAND_DISPLAY=${waylandSocket.name}",
            "XDG_SESSION_TYPE=wayland",
            "GDK_BACKEND=wayland",
            "QT_QPA_PLATFORM=wayland",
            "MOZ_ENABLE_WAYLAND=1",
            "SDL_VIDEODRIVER=wayland",
        ))

        // Mode-specific graphics env
        cmd.addAll(graphicsEnv)

        // Fast path
        if (cpuPinning && fastLane.isFile) {
            cmd.add("LD_PRELOAD=/usr/local/lib/libfastpath.so")
        }

        // Execute script
        cmd.add("/bin/sh")
        cmd.add("-c")
        cmd.add(script)

        return cmd
    }

    /** Stop all proot processes */
    fun stop() {
        killAll()
    }

    /** Kill all proot and guest processes */
    fun killAll() {
        val prootPath = prootBinary.path
        val loaderPath = prootLoader.path
        for (dir in File("/proc").listFiles().orEmpty()) {
            val pid = dir.name.toIntOrNull() ?: continue
            val argv0 = runCatching { File(dir, "cmdline").readBytes().takeWhile { it != 0.toByte() }.toByteArray().decodeToString() }.getOrNull()
            val exe = runCatching { android.system.Os.readlink(File(dir, "exe").path) }.getOrNull()
            if (argv0 == prootPath || exe == loaderPath) {
                runCatching { android.system.Os.kill(pid, android.system.OsConstants.SIGKILL) }
            }
        }
    }

    /** Execute a script in the guest (proot), stderr merged to stdout */
    fun process(
        script: String,
        keepChildren: Boolean = false,
        fakeRoot: Boolean = false,
    ): ProcessBuilder {
        return ProcessBuilder(command(script, keepChildren, fakeRoot)).apply {
            environment().apply {
                clear()
                put("PROOT_LOADER", prootLoader.path)
                put("PROOT_TMP_DIR", tmpDir.path)
                put("LD_LIBRARY_PATH", nativeDir.path)
                if (rootfsDir.isDirectory && (linkStore.isDirectory || linkStore.mkdirs())) {
                    put("PROOT_L2S_DIR", linkStore.canonicalPath)
                }
                if (!cpuPinning) {
                    put("PROOT_HOME_CPU", "off")
                    put("PROOT_FASTPATH", "off")
                }
            }
            redirectErrorStream(true)
        }
    }

    /** Execute a script with PTY (for terminal) */
    fun ptyCommand(script: String): Pair<List<String>, List<String>> {
        val builder = process(script)
        return builder.command() to builder.environment().map { (name, value) -> "$name=$value" }
    }

    /** Check for rootfs updates via agentic update system */
    suspend fun checkForUpdates(): UpdateStatus = withContext(Dispatchers.IO) {
        try {
            val result = process("omadeck-update check").start()
            val output = result.inputStream.bufferedReader().readText()
            val exitCode = result.waitFor()
            parseUpdateStatus(output, exitCode)
        } catch (e: Exception) {
            UpdateStatus.Error(e.message ?: "Failed to check updates")
        }
    }

    /** Download a rootfs update */
    suspend fun downloadUpdate(version: String? = null): UpdateResult = withContext(Dispatchers.IO) {
        try {
            val cmd = if (version != null) "omadeck-update download $version" else "omadeck-update download"
            val result = process(cmd).start()
            val output = result.inputStream.bufferedReader().readText()
            val exitCode = result.waitFor()
            if (exitCode == 0) UpdateResult.Success(version ?: "latest") else UpdateResult.Failure(output)
        } catch (e: Exception) {
            UpdateResult.Failure(e.message ?: "Download failed")
        }
    }

    /** Apply a downloaded rootfs update (atomic swap) */
    suspend fun applyUpdate(version: String): UpdateResult = withContext(Dispatchers.IO) {
        try {
            val result = process("omadeck-update apply $version").start()
            val output = result.inputStream.bufferedReader().readText()
            val exitCode = result.waitFor()
            if (exitCode == 0) {
                killAll()
                UpdateResult.Success(version)
            } else UpdateResult.Failure(output)
        } catch (e: Exception) {
            UpdateResult.Failure(e.message ?: "Apply failed")
        }
    }

    /** Get current rootfs version */
    fun getCurrentVersion(): String {
        val versionFile = File(rootfsDir, "etc/omadeck-rootfs-version")
        return versionFile.readText().trim().takeIf { it.isNotEmpty() } ?: "unknown"
    }

    /** Get update status for UI */
    val updateStatus: MutableLiveData<UpdateStatus> = MutableLiveData()

    /** Refresh update status */
    fun refreshUpdateStatus() {
        scope.launch { updateStatus.postValue(checkForUpdates()) }
    }

    companion object {
        private const val CPU_PINNING = "proot_cpu_pinning"
        private const val GUEST_CJK_FONT = "/usr/share/fonts/android/NotoSansCJK-Regular.ttc"

        // Software rendering (home mode)
        private val SOFTWARE_ENV = listOf(
            "LIBGL_ALWAYS_SOFTWARE=1",
            "GALLIUM_DRIVER=llvmpipe",
            "MESA_LOADER_DRIVER_OVERRIDE=kms_swrast",
        )

        // Hardware rendering (gaming mode)
        private val HARDWARE_ENV = listOf(
            "LIBGL_ALWAYS_SOFTWARE=0",
            "VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json:/usr/share/vulkan/icd.d/lvp_icd.aarch64.json",
        )
    }
}

/** Update check result */
sealed class UpdateStatus {
    data class Available(val current: String, val latest: String, val url: String, val sha256: String) : UpdateStatus()
    object UpToDate : UpdateStatus()
    object NotInstalled : UpdateStatus()
    data class Error(val message: String) : UpdateStatus()
}

/** Update operation result */
sealed class UpdateResult {
    data class Success(val version: String) : UpdateResult()
    data class Failure(val message: String) : UpdateResult()
}

private fun parseUpdateStatus(output: String, exitCode: Int): UpdateStatus {
    val lines = output.lines().filter { it.isNotBlank() }
    if (exitCode != 0) return UpdateStatus.Error("Exit code $exitCode")
    
    var current = "unknown"
    var latest = "unknown"
    var url = ""
    var sha256 = ""
    var status = ""
    
    for (line in lines) {
        if (line.startsWith("Current:")) current = line.substringAfter(":").trim()
        else if (line.startsWith("Latest:")) latest = line.substringAfter(":").trim()
        else if (line.startsWith("URL:")) url = line.substringAfter(":").trim()
        else if (line.startsWith("SHA256:")) sha256 = line.substringAfter(":").trim()
        else if (line == "UPDATE_AVAILABLE") status = "UPDATE_AVAILABLE"
        else if (line == "UP_TO_DATE") status = "UP_TO_DATE"
        else if (line == "NOT_INSTALLED") status = "NOT_INSTALLED"
    }
    
    return when (status) {
        "UPDATE_AVAILABLE" -> UpdateStatus.Available(current, latest, url, sha256)
        "UP_TO_DATE" -> UpdateStatus.UpToDate
        "NOT_INSTALLED" -> UpdateStatus.NotInstalled
        else -> UpdateStatus.Error("Unknown status: $output")
    }
}

private fun deleteTree(dir: File) {
    if (dir.exists()) {
        dir.walkBottomUp().forEach { it.delete() }
    }
}

private fun File.relativeTo(other: File): File {
    val thisPath = canonicalPath
    val otherPath = other.canonicalPath
    if (thisPath.startsWith(otherPath)) {
        return File(thisPath.substring(otherPath.length).removePrefix("/"))
    }
    return this
}