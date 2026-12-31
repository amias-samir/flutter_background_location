package com.samir.flutter_background_location

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.Settings
import androidx.annotation.RequiresApi
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

class FlutterBackgroundLocationPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var applicationContext: Context
    private lateinit var stateStore: TrackingStateStore
    private lateinit var access: CaptureAccess
    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var locationChannel: EventChannel? = null
    private var activityChannel: EventChannel? = null
    private var statusChannel: EventChannel? = null
    private var locationStreamHandler: TrackingStreamHandler? = null
    private var activityStreamHandler: TrackingStreamHandler? = null
    private var statusStreamHandler: TrackingStreamHandler? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingPermissionOptions: PermissionRequestOptions? = null
    private var permissionRequestStage = PermissionRequestStage.NONE
    private lateinit var permissionDenials: PermissionDenials

    // The permissions of the request on screen, with their rationale flags
    // before it, and when it was made.
    private var askedPermissions: Map<String, Boolean> = emptyMap()
    private var askedAt = 0L
    private val exportExecutor = Executors.newSingleThreadExecutor()
    private val activeExports = ConcurrentHashMap<String, ActiveExport>()
    private val engineInstanceId = UUID.randomUUID().toString()

    // The uploads the phone stays awake for.
    private val uploads = HashMap<Int, CaptureProcessor.Token>()
    private var lastUpload = 0

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = binding.applicationContext
        DiagnosticsMode.load(applicationContext)
        AppVisibility.watch(applicationContext)
        stateStore = TrackingStateStore(applicationContext)
        access = CaptureAccess(applicationContext)
        permissionDenials = PermissionDenials(
            applicationContext.getSharedPreferences(
                PermissionDenials.PREFERENCES_NAME,
                Context.MODE_PRIVATE,
            ),
        )

        methodChannel = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }

        locationStreamHandler = TrackingStreamHandler(
            StreamKind.LOCATION,
            { stateStore.statusMap() },
            applicationContext,
        )
        activityStreamHandler = TrackingStreamHandler(
            kind = StreamKind.ACTIVITY,
            currentStatus = { stateStore.statusMap() },
        )
        statusStreamHandler = TrackingStreamHandler(
            kind = StreamKind.STATUS,
            currentStatus = { stateStore.statusMap() },
        )

        locationChannel = EventChannel(binding.binaryMessenger, LOCATION_EVENT_CHANNEL).also {
            it.setStreamHandler(locationStreamHandler)
        }
        activityChannel = EventChannel(binding.binaryMessenger, ACTIVITY_EVENT_CHANNEL).also {
            it.setStreamHandler(activityStreamHandler)
        }
        statusChannel = EventChannel(binding.binaryMessenger, STATUS_EVENT_CHANNEL).also {
            it.setStreamHandler(statusStreamHandler)
        }
        RouteDatabaseGuard.of(applicationContext).addListener(routeDatabaseDeleted)
    }

    // An error on the status stream makes Dart look at the phone and at its
    // storage again; there it finds the file gone and opens a new one.
    private val routeDatabaseDeleted: () -> Unit = {
        mainHandler.post {
            statusStreamHandler?.fail("route_database_deleted", "Android deleted the route database.")
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        RouteDatabaseGuard.of(applicationContext).also { guard ->
            guard.removeListener(routeDatabaseDeleted)
            // No Dart code is left that could read it. Off the main thread:
            // the guard may be writing a large file out.
            Thread({ guard.closed(this) }, "fbl-route-database").start()
        }
        NativeCommandCoordinator.shared.release(engineInstanceId, null)
        uploads.values.forEach(LocationTrackingService::endUpload)
        uploads.clear()
        methodChannel?.setMethodCallHandler(null)
        locationChannel?.setStreamHandler(null)
        activityChannel?.setStreamHandler(null)
        statusChannel?.setStreamHandler(null)
        locationStreamHandler?.dispose()
        activityStreamHandler?.dispose()
        statusStreamHandler?.dispose()
        methodChannel = null
        locationChannel = null
        activityChannel = null
        statusChannel = null
        exportExecutor.execute {
            activeExports.values.forEach { abortActiveExport(it, deleteCommitted = true) }
            activeExports.clear()
        }
        // The abort above still runs; the thread then ends instead of idling
        // for the life of the process after every engine detach.
        exportExecutor.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attachActivity(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attachActivity(binding)
    }

    override fun onDetachedFromActivity() {
        detachActivity()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialize" -> initialize(call, result)
            "requestPermissions" -> requestPermissions(call, result)
            "getPermissionStatus" -> {
                result.success(permissionStatus())
                // Asked when the user comes back from settings.
                LocationTrackingService.reviewAccess()
            }
            "acquireCommandLease" -> acquireCommandLease(call, result)
            "releaseCommandLease" -> releaseCommandLease(call, result)
            "startTrackingV2" -> executeLeasedCommand(call, result) { leasedResult ->
                startTracking(call, leasedResult)
            }
            "pauseTrackingV2" -> executeLeasedCommand(call, result) { leasedResult ->
                pauseTracking(call, leasedResult)
            }
            "resumeTrackingV2" -> executeLeasedCommand(call, result) { leasedResult ->
                resumeTracking(call, leasedResult)
            }
            "stopTrackingV2" -> executeLeasedCommand(call, result) { leasedResult ->
                stopTracking(call, leasedResult)
            }
            "updateConfigV2" -> executeLeasedCommand(call, result) { leasedResult ->
                updateConfig(call, leasedResult)
            }
            "startTracking" -> executeLegacyCommand(result) { startTracking(call, result) }
            "pauseTracking" -> executeLegacyCommand(result) { pauseTracking(call, result) }
            "resumeTracking" -> executeLegacyCommand(result) { resumeTracking(call, result) }
            "stopTracking" -> executeLegacyCommand(result) { stopTracking(call, result) }
            "updateConfig" -> executeLegacyCommand(result) { updateConfig(call, result) }
            "isTracking" -> result.success(stateStore.isActuallyTracking())
            "getState" -> LocationTrackingService.flushStepCount {
                result.success(stateStore.statusMap())
            }
            "getLastLocation" -> result.success(TrackingEventBus.lastLocation)
            "getStepCounterDiagnostics" -> result.success(StepCounter.diagnostics())
            "getPendingLocations" -> pendingLocations(result)
            "getPendingLocationsPage" -> pendingLocationsPage(call, result)
            "getNativeJournalDiagnostic" -> nativeJournalDiagnostic(call, result)
            "getJournaledFixCounts" -> journaledFixCounts(call, result)
            "acknowledgeLocations" -> acknowledgeLocations(call, result)
            "clearNativeTrackData" -> clearNativeTrackData(call, result)
            "prepareRouteDatabase" -> prepareRouteDatabase(call, result)
            "checkRouteDatabase" -> withRouteDatabase(call, result, "fbl-route-check") {
                RouteDatabaseCheck.of(applicationContext).findsDamage(it, System.currentTimeMillis())
            }
            "setAsideRouteDatabase" -> withRouteDatabase(call, result, "fbl-route-database") {
                RouteDatabaseLocation.setAside(it, RouteDatabaseGuard.of(applicationContext))
            }
            "getStorageReport" -> storageReport(call, result)
            "holdProcessor" -> result.success(holdProcessor())
            "clearRecordingDays" -> if (LocationTrackingService.forgetRecordingDays(applicationContext)) {
                result.success(null)
            } else {
                result.error(
                    "native_clear_failed",
                    "The days of the support report could not be cleared.",
                    null,
                )
            }
            "releaseProcessor" -> {
                call.argument<Int>("hold")?.let(uploads::remove)
                    ?.let(LocationTrackingService::endUpload)
                result.success(null)
            }
            // The folder decides on Android; only iOS marks the open files.
            // Dart has the database open now and heard what happened to the
            // one before.
            "applyRouteDatabaseBackup" -> {
                call.argument<String>("path")?.takeIf { it.isNotBlank() }?.let { path ->
                    Thread({
                        RouteDatabaseGuard.of(applicationContext).hold(File(path), user = this)
                    }, "fbl-route-database").start()
                }
                result.success(true)
            }
            // Dart closes its database: a file that goes from now on, the
            // app deleted itself. Answered when the guard knows.
            "routeDatabaseClosing" -> {
                val path = call.argument<String>("path")?.takeIf { it.isNotBlank() }
                Thread({
                    RouteDatabaseGuard.of(applicationContext).closed(this, path?.let(::File))
                    mainHandler.post { result.success(null) }
                }, "fbl-route-database").start()
            }
            "acknowledgePendingUserAction" -> acknowledgePendingUserAction(call, result)
            "getProtocolInfo" -> result.success(protocolInfo())
            "getCapabilities" -> result.success(capabilities())
            "getDeviceReport" -> result.success(deviceReport())
            "getBatteryOptimizationStatus" -> result.success(batteryOptimizationStatus())
            "openBatteryOptimizationSettings" -> openSettings(
                Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS,
                result,
            )
            "openAppSettings" -> openAppSettings(result)
            "openLocationSettings" -> openSettings(Settings.ACTION_LOCATION_SOURCE_SETTINGS, result)
            "exportToDownloads" -> exportToDownloads(call, result)
            "deleteDownloadExport" -> deleteDownloadExport(call, result)
            "beginExportToDownloadsV2" -> beginExportToDownloadsV2(call, result)
            "appendExportToDownloadsV2" -> appendExportToDownloadsV2(call, result)
            "commitExportToDownloadsV2" -> commitExportToDownloadsV2(call, result)
            "abortExportToDownloadsV2" -> abortExportToDownloadsV2(call, result)
            "copyExportToCacheV2" -> copyExportToCacheV2(call, result)
            "deleteExportDestinationV2" -> deleteExportDestinationV2(call, result)
            "deleteUnfinishedExports" -> deleteUnfinishedExports(call, result)
            else -> result.notImplemented()
        }
    }

    private fun prepareRouteDatabase(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank()) {
            result.error("invalid_arguments", "A database path is required.", null)
            return
        }
        val includeInBackup = call.argument<Boolean>("includeInBackup") ?: false
        val detailed = call.argument<Boolean>("detailed") ?: false
        val check = RouteDatabaseCheck.of(applicationContext)
        val guard = RouteDatabaseGuard.of(applicationContext)
        // Folding the log of a large database into it takes a while, and so
        // does checking one.
        Thread({
            val placement = RouteDatabaseLocation.resolve(
                usual = File(path),
                noBackupFolder = applicationContext.noBackupFilesDir,
                includeInBackup = includeInBackup,
                isDamaged = {
                    RouteDatabaseLocation.isUnreadable(it) ||
                        check.findsDamageBeforeOpening(it, System.currentTimeMillis())
                },
                guard = guard,
            )
            // Kept from here on: the opening itself reads pages, and Android
            // deletes the file at the first damaged one.
            guard.hold(placement.file, user = this, opened = false)
            // Android deleted the database at a damaged page and nothing of
            // it could be kept: the app says so instead of showing no routes.
            val lost = RouteDatabaseGuard.lost(applicationContext, placement.file)
            mainHandler.post {
                result.success(
                    if (detailed) placement.toMap() + ("routesLost" to lost) else placement.file.absolutePath,
                )
            }
        }, "fbl-route-database").start()
    }

    /** Answers with what [work] finds out about the database at `path`, off the main thread. */
    private fun withRouteDatabase(
        call: MethodCall,
        result: MethodChannel.Result,
        thread: String,
        work: (File) -> Any,
    ) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank()) {
            result.error("invalid_arguments", "A database path is required.", null)
            return
        }
        Thread({
            val answer = work(File(path))
            mainHandler.post { result.success(answer) }
        }, thread).start()
    }

    private fun storageReport(call: MethodCall, result: MethodChannel.Result) {
        val directoryName = safeExportPart(call.argument<String>("exportDirectoryName"))
            ?: "flutter_background_location"
        Thread({
            val report = StorageReport.map(applicationContext, directoryName)
            mainHandler.post { result.success(report) }
        }, "fbl-storage-report").start()
    }

    private fun acquireCommandLease(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val trackId = arguments?.get("trackId") as? String
        val sessionControlToken = arguments?.get("sessionControlToken") as? String
        if (trackId.isNullOrBlank() || sessionControlToken.isNullOrBlank()) {
            result.error(
                "native_command_lease_invalid",
                "A track ID and session-control token are required.",
                null,
            )
            return
        }
        try {
            val lease = NativeCommandCoordinator.shared.acquire(
                stateStore,
                engineInstanceId,
                trackId,
                sessionControlToken,
            )
            result.success(
                mapOf(
                    "engineLeaseToken" to lease.engineLeaseToken,
                    "commandRevision" to stateStore.commandRevision,
                ),
            )
        } catch (error: NativeCommandCoordinator.Rejection) {
            result.error(error.code, error.message, redactedCommandState())
        } catch (error: Exception) {
            result.error(
                "native_state_persistence_failed",
                safeErrorMessage("Could not persist the native command lease.", error),
                redactedCommandState(),
            )
        }
    }

    private fun releaseCommandLease(call: MethodCall, result: MethodChannel.Result) {
        val token = (call.arguments as? Map<*, *>)?.get("engineLeaseToken") as? String
        NativeCommandCoordinator.shared.release(engineInstanceId, token)
        result.success(true)
    }

    private fun executeLegacyCommand(
        result: MethodChannel.Result,
        operation: () -> Unit,
    ) {
        if (NativeCommandCoordinator.shared.hasLease()) {
            result.error(
                "native_command_lease_conflict",
                "A negotiated command lease owns native lifecycle changes.",
                redactedCommandState(),
            )
            return
        }
        operation()
    }

    private fun executeLeasedCommand(
        call: MethodCall,
        result: MethodChannel.Result,
        operation: (MethodChannel.Result) -> Unit,
    ) {
        val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val permit = try {
            NativeCommandCoordinator.shared.begin(stateStore, engineInstanceId, arguments)
        } catch (error: NativeCommandCoordinator.Rejection) {
            result.error(error.code, error.message, redactedCommandState())
            return
        }
        if (permit.replayed) {
            result.success(stateStore.statusMap() + ("commandRevision" to permit.revision))
            return
        }
        val reply = object : MethodChannel.Result {
            override fun success(value: Any?) {
                try {
                    val revision = NativeCommandCoordinator.shared.complete(stateStore, permit)
                    val response = when (value) {
                        is Map<*, *> -> value.entries.associate { it.key.toString() to it.value } +
                            ("commandRevision" to revision)
                        else -> mapOf("value" to value, "commandRevision" to revision)
                    }
                    result.success(response)
                } catch (error: NativeCommandCoordinator.Rejection) {
                    result.error(error.code, error.message, redactedCommandState())
                } catch (error: Exception) {
                    result.error(
                        "native_state_persistence_failed",
                        safeErrorMessage("Could not persist the native command result.", error),
                        redactedCommandState(),
                    )
                }
            }

            override fun error(code: String, message: String?, details: Any?) {
                NativeCommandCoordinator.shared.fail(permit)
                result.error(code, message, details)
            }

            override fun notImplemented() {
                NativeCommandCoordinator.shared.fail(permit)
                result.notImplemented()
            }
        }
        try {
            operation(reply)
        } catch (error: Exception) {
            // An unanswered command would keep its reservation, and every
            // later one would be refused as still in progress.
            reply.error(
                "native_state_persistence_failed",
                safeErrorMessage("The native command could not be applied.", error),
                redactedCommandState(),
            )
        }
    }

    private fun redactedCommandState(): Map<String, Any?> = mapOf(
        "state" to stateStore.state,
        "isTracking" to stateStore.isActuallyTracking(),
        "isPaused" to stateStore.isPaused,
        "commandRevision" to stateStore.commandRevision,
    )

    private fun exportToDownloads(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val directoryName = safeExportPart(arguments?.get("directoryName") as? String)
            ?: "flutter_background_location"
        val fileName = safeExportPart(arguments?.get("fileName") as? String)
        val contents = arguments?.get("contents") as? String
        val mimeType = arguments?.get("mimeType") as? String ?: "application/octet-stream"
        if (fileName == null || contents == null) {
            result.error("invalid_export", "Export requires fileName and contents.", null)
            return
        }

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q && !hasLegacyPublicExportPermission()) {
            result.error(
                "export_storage_permission_required",
                "Writing exports to public Downloads on Android 9 and lower requires WRITE_EXTERNAL_STORAGE. Request it from the user's Export action or provide a custom ExportFileWriter.",
                mapOf("apiLevel" to Build.VERSION.SDK_INT),
            )
            return
        }
        // The file of a long route takes seconds to write on a slow phone.
        exportExecutor.execute {
            try {
                exportSuccess(result, writeExport(directoryName, fileName, contents, mimeType))
            } catch (error: Throwable) {
                exportFailure(result, "export_failed", error)
            }
        }
    }

    /** Writes the whole of [contents] into a new file and returns its path. */
    private fun writeExport(
        directoryName: String,
        fileName: String,
        contents: String,
        mimeType: String,
    ): String {
        val relativePath = "${Environment.DIRECTORY_DOWNLOADS}/$directoryName"
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val directory = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                directoryName,
            )
            check(directory.exists() || directory.mkdirs()) {
                "Could not create the export directory."
            }
            val file = uniqueExportFile(directory, fileName)
            val temporary = UnfinishedExports.fileFor(file)
            try {
                temporary.writeText(contents, Charsets.UTF_8)
                check(temporary.renameTo(file)) { "Could not publish the export." }
            } finally {
                temporary.delete()
            }
            return file.absolutePath
        }
        val displayName = uniqueMediaStoreExportName(relativePath, fileName)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val resolver = applicationContext.contentResolver
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("Could not create the export file.")
        try {
            resolver.openOutputStream(uri, "w")?.use { stream ->
                stream.write(contents.toByteArray(Charsets.UTF_8))
            } ?: throw IllegalStateException("Could not open export output stream.")
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (error: Throwable) {
            resolver.delete(uri, null, null)
            throw error
        }
        return publishedExport(uri, relativePath, displayName).fileIn(sharedStorage()).absolutePath
    }

    /** The shared storage of the user who runs the app, not always the first. */
    @Suppress("DEPRECATION")
    private fun sharedStorage(): File = Environment.getExternalStorageDirectory()

    /**
     * Whether a file lies at [place] although nothing could be deleted there.
     * Then it is not this app's: one from before the app was installed anew,
     * whose routes came back out of a backup. Android 10 shows an app no file
     * of another, so there the answer is always no.
     */
    private fun isStillThere(place: ExportPlace?): Boolean = try {
        place?.fileIn(sharedStorage())?.exists() == true
    } catch (_: Throwable) {
        false
    }

    /**
     * Where the system put an export, read back once it is published. A name
     * that a file of another app has, or one of this app from before it was
     * installed anew, gets a number from the system that nothing else tells.
     */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun publishedExport(uri: Uri, relativePath: String, displayName: String): ExportPlace {
        val asked = ExportPlace(relativePath, displayName)
        return try {
            applicationContext.contentResolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { row ->
                if (row.moveToFirst()) ExportPlace.of(row.getString(0), row.getString(1)) else null
            } ?: asked
        } catch (_: Throwable) {
            asked
        }
    }

    /** Whether [uri] still is the export that was written to [place] in the time [writtenMs]. */
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun isExport(uri: Uri, place: ExportPlace?, writtenMs: LongRange?): Boolean = try {
        applicationContext.contentResolver.query(
            uri,
            arrayOf(
                MediaStore.MediaColumns.RELATIVE_PATH,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.DATE_ADDED,
            ),
            null,
            null,
            null,
        )?.use { row ->
            !row.moveToFirst() || ExportPlace.isExport(
                recorded = place,
                found = ExportPlace.of(row.getString(0), row.getString(1)),
                addedAtSeconds = if (row.isNull(2)) null else row.getLong(2),
                writtenMs = writtenMs,
            )
        } ?: true
    } catch (_: Throwable) {
        true
    }

    private fun beginExportToDownloadsV2(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val directoryName = safeExportPart(arguments?.get("directoryName") as? String)
            ?: "flutter_background_location"
        val fileName = safeExportPart(arguments?.get("fileName") as? String)
        val mimeType = (arguments?.get("mimeType") as? String)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: "application/octet-stream"
        if (fileName == null) {
            result.error("invalid_export", "Export requires a safe fileName.", null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q && !hasLegacyPublicExportPermission()) {
            result.error(
                "export_storage_permission_required",
                "Public Downloads export requires WRITE_EXTERNAL_STORAGE on Android 9 and lower.",
                mapOf("apiLevel" to Build.VERSION.SDK_INT),
            )
            return
        }

        exportExecutor.execute {
            try {
                val relativePath = "${Environment.DIRECTORY_DOWNLOADS}/$directoryName"
                val handleId = UUID.randomUUID().toString()
                val active = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val displayName = uniqueMediaStoreExportName(relativePath, fileName)
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
                        put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
                        put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                    }
                    val resolver = applicationContext.contentResolver
                    val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                        ?: throw IllegalStateException("Could not create the export destination.")
                    try {
                        val output = resolver.openOutputStream(uri, "w")
                            ?: throw IllegalStateException("Could not open the export destination.")
                        ActiveExport(
                            handleId = handleId,
                            output = output,
                            contentUri = uri,
                            temporaryFile = null,
                            destinationFile = null,
                            displayName = displayName,
                            mimeType = mimeType,
                            displayPath = "$relativePath/$displayName",
                            userVisible = true,
                            place = ExportPlace(relativePath, displayName),
                        )
                    } catch (error: Throwable) {
                        resolver.delete(uri, null, null)
                        throw error
                    }
                } else {
                    val directory = File(
                        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                        directoryName,
                    )
                    if (!directory.exists() && !directory.mkdirs()) {
                        throw IllegalStateException("Could not create the export directory.")
                    }
                    val destination = uniqueExportFile(directory, fileName)
                    val temporary = UnfinishedExports.fileFor(destination)
                    ActiveExport(
                        handleId = handleId,
                        output = FileOutputStream(temporary),
                        contentUri = null,
                        temporaryFile = temporary,
                        destinationFile = destination,
                        displayName = destination.name,
                        mimeType = mimeType,
                        displayPath = destination.absolutePath,
                        userVisible = true,
                    )
                }
                activeExports[handleId] = active
                exportSuccess(result, mapOf("handleId" to handleId))
            } catch (error: Throwable) {
                exportFailure(result, "export_failed", error)
            }
        }
    }

    private fun appendExportToDownloadsV2(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val handleId = arguments?.get("handleId") as? String
        val bytes = arguments?.get("bytes") as? ByteArray
        if (handleId.isNullOrBlank() || bytes == null || bytes.size > MAX_EXPORT_CHUNK_BYTES) {
            result.error(
                "invalid_export_chunk",
                "Export append requires a handle and at most 1 MiB of bytes.",
                null,
            )
            return
        }
        exportExecutor.execute {
            val active = activeExports[handleId]
            if (active == null || active.committed) {
                exportError(result, "export_handle_not_found", "The export handle is not active.")
                return@execute
            }
            try {
                active.output?.write(bytes)
                    ?: throw IllegalStateException("The export output is closed.")
                exportSuccess(result, true)
            } catch (error: Throwable) {
                activeExports.remove(handleId)
                abortActiveExport(active, deleteCommitted = true)
                exportFailure(result, "export_failed", error)
            }
        }
    }

    private fun commitExportToDownloadsV2(call: MethodCall, result: MethodChannel.Result) {
        val handleId = (call.arguments as? Map<*, *>)?.get("handleId") as? String
        if (handleId.isNullOrBlank()) {
            result.error("invalid_export", "Export commit requires a handle.", null)
            return
        }
        exportExecutor.execute {
            val active = activeExports.remove(handleId)
            if (active == null || active.committed) {
                exportError(result, "export_handle_not_found", "The export handle is not active.")
                return@execute
            }
            try {
                active.output?.flush()
                active.output?.close()
                active.output = null
                val contentUri = active.contentUri
                val destinationFile = active.destinationFile
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && contentUri != null) {
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.IS_PENDING, 0)
                    }
                    active.place?.let { asked ->
                        // Another export may have got the name meanwhile.
                        val name = ExportPlace.freeName(asked.displayName) {
                            isStillThere(ExportPlace(asked.relativePath, it))
                        }
                        if (name != asked.displayName) {
                            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                        }
                    }
                    val updated = applicationContext.contentResolver.update(
                        contentUri,
                        values,
                        null,
                        null,
                    )
                    if (updated < 1) throw IllegalStateException("Could not publish the export.")
                    active.place?.let { asked ->
                        active.place = publishedExport(contentUri, asked.relativePath, asked.displayName)
                    }
                } else if (destinationFile != null) {
                    val temporary = active.temporaryFile
                        ?: throw IllegalStateException("The temporary export is missing.")
                    if (!temporary.renameTo(destinationFile)) {
                        throw IllegalStateException("Could not atomically publish the export.")
                    }
                }
                active.committed = true
                exportSuccess(result, active.destinationMap())
            } catch (error: Throwable) {
                abortActiveExport(active, deleteCommitted = true)
                exportFailure(result, "export_failed", error)
            }
        }
    }

    private fun abortExportToDownloadsV2(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val handleId = arguments?.get("handleId") as? String
        if (handleId.isNullOrBlank()) {
            result.error("invalid_export", "Export abort requires a handle.", null)
            return
        }
        val deleteCommitted = arguments?.get("deleteCommitted") as? Boolean ?: false
        val suppliedUri = (arguments?.get("contentUri") as? String)?.let(Uri::parse)
        val suppliedPath = arguments?.get("localFilePath") as? String
        exportExecutor.execute {
            try {
                val active = activeExports.remove(handleId)
                if (active != null) {
                    abortActiveExport(active, deleteCommitted)
                } else if (deleteCommitted) {
                    if (suppliedUri != null && isManagedDownloadUri(suppliedUri)) {
                        applicationContext.contentResolver.delete(suppliedUri, null, null)
                    } else if (suppliedPath != null) {
                        deleteSafePublicExportPath(suppliedPath)
                    }
                }
                exportSuccess(result, true)
            } catch (error: Throwable) {
                exportFailure(result, "delete_export_failed", error)
            }
        }
    }

    private fun copyExportToCacheV2(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val rawUri = arguments?.get("contentUri") as? String
        val destinationPath = arguments?.get("destinationPath") as? String
        if (rawUri.isNullOrBlank() || destinationPath.isNullOrBlank()) {
            result.error("invalid_export", "Share copy requires a URI and destination.", null)
            return
        }
        exportExecutor.execute {
            var destination: File? = null
            try {
                val uri = Uri.parse(rawUri)
                if (uri.scheme != "content") throw IllegalArgumentException("A content URI is required.")
                destination = File(destinationPath).canonicalFile
                val cacheRoot = applicationContext.cacheDir.canonicalFile
                if (!destination.path.startsWith(cacheRoot.path + File.separator)) {
                    throw SecurityException("Share copy destination is outside app cache.")
                }
                destination.parentFile?.mkdirs()
                applicationContext.contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(destination).use { output ->
                        val buffer = ByteArray(MAX_EXPORT_CHUNK_BYTES)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            output.write(buffer, 0, read)
                        }
                        output.flush()
                    }
                } ?: throw IllegalStateException("The export URI is not readable.")
                exportSuccess(result, true)
            } catch (error: Throwable) {
                destination?.delete()
                exportFailure(result, "share_copy_failed", error)
            }
        }
    }

    private fun deleteExportDestinationV2(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val contentUri = (arguments?.get("contentUri") as? String)?.let(Uri::parse)
        val localFilePath = arguments?.get("localFilePath") as? String
        if ((contentUri == null) == (localFilePath == null)) {
            result.error(
                "invalid_export",
                "Delete requires exactly one managed export access handle.",
                null,
            )
            return
        }
        exportExecutor.execute {
            try {
                val removed = if (contentUri != null) {
                    if (!isManagedDownloadUri(contentUri)) {
                        throw SecurityException("Export URI is outside MediaStore Downloads.")
                    }
                    val place = ExportPlace.below(
                        Environment.DIRECTORY_DOWNLOADS,
                        arguments?.get("displayPath") as? String,
                    )
                    val from = (arguments?.get("writtenFromMs") as? Number)?.toLong()
                    val to = (arguments?.get("writtenToMs") as? Number)?.toLong()
                    val deleted =
                        isExport(contentUri, place, if (from == null || to == null) null else from..to) &&
                            applicationContext.contentResolver.delete(contentUri, null, null) > 0
                    if (!deleted && isStillThere(place)) {
                        throw IllegalStateException("The export is no longer this app's.")
                    }
                    deleted
                } else {
                    val candidate = File(localFilePath!!).canonicalFile
                    val existed = candidate.exists()
                    deleteSafePublicExportPath(candidate.path)
                    existed
                }
                exportSuccess(result, removed)
            } catch (error: Throwable) {
                exportFailure(result, "delete_export_failed", error)
            }
        }
    }

    /** Deletes what exports of a killed app left behind; those that run stay. */
    private fun deleteUnfinishedExports(call: MethodCall, result: MethodChannel.Result) {
        val directoryName = safeExportPart(call.argument<String>("directoryName"))
            ?: "flutter_background_location"
        exportExecutor.execute {
            try {
                val running = activeExports.values
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val uris = running.mapNotNullTo(HashSet()) { it.contentUri }
                    val resolver = applicationContext.contentResolver
                    for (uri in unfinishedDownloads(directoryName) - uris) {
                        resolver.delete(uri, null, null)
                    }
                } else if (hasLegacyPublicExportPermission()) {
                    UnfinishedExports.delete(
                        File(
                            Environment.getExternalStoragePublicDirectory(
                                Environment.DIRECTORY_DOWNLOADS,
                            ),
                            directoryName,
                        ),
                        except = running.mapNotNullTo(HashSet()) { it.temporaryFile },
                    )
                }
                exportSuccess(result, true)
            } catch (error: Throwable) {
                exportFailure(result, "delete_export_failed", error)
            }
        }
    }

    /** The system shows an app only its own unfinished files. */
    @RequiresApi(Build.VERSION_CODES.Q)
    @Suppress("DEPRECATION")
    private fun unfinishedDownloads(directoryName: String): List<Uri> {
        val downloads = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val found = ArrayList<Uri>()
        applicationContext.contentResolver.query(
            // The newer way to ask needs API 30.
            MediaStore.setIncludePending(downloads),
            arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.IS_PENDING} = 1 AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ?",
            arrayOf("${Environment.DIRECTORY_DOWNLOADS}/$directoryName/"),
            null,
        )?.use { rows ->
            while (rows.moveToNext()) {
                found.add(ContentUris.withAppendedId(downloads, rows.getLong(0)))
            }
        }
        return found
    }

    private fun abortActiveExport(active: ActiveExport, deleteCommitted: Boolean) {
        try {
            active.output?.close()
        } catch (_: Throwable) {
            // Continue cleanup.
        }
        active.output = null
        active.temporaryFile?.delete()
        if (!active.committed || deleteCommitted) {
            active.contentUri?.let {
                applicationContext.contentResolver.delete(it, null, null)
            }
            if (deleteCommitted) active.destinationFile?.delete()
        }
    }

    private fun deleteSafePublicExportPath(rawPath: String) {
        val candidate = File(rawPath).canonicalFile
        val downloads = Environment
            .getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            .canonicalFile
        if (!candidate.path.startsWith(downloads.path + File.separator)) {
            throw SecurityException("Export path is outside public Downloads.")
        }
        candidate.delete()
    }

    private fun isManagedDownloadUri(uri: Uri): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val root = MediaStore.Downloads.EXTERNAL_CONTENT_URI.toString().trimEnd('/')
        return uri.scheme == "content" && uri.toString().startsWith("$root/")
    }

    private fun exportSuccess(result: MethodChannel.Result, value: Any?) {
        mainHandler.post { result.success(value) }
    }

    private fun exportError(result: MethodChannel.Result, code: String, message: String) {
        mainHandler.post { result.error(code, message, null) }
    }

    private fun exportFailure(
        result: MethodChannel.Result,
        code: String,
        error: Throwable,
    ) {
        mainHandler.post {
            result.error(code, safeErrorMessage("The native export operation failed.", error), null)
        }
    }

    private fun clearNativeTrackData(call: MethodCall, result: MethodChannel.Result) {
        val trackId = (call.arguments as? Map<*, *>)?.get("trackId") as? String
        if (trackId.isNullOrBlank()) {
            result.error("invalid_track_id", "Native cleanup requires a trackId.", null)
            return
        }
        val accepted = PendingLocationCoordinator.executeForResult(
            context = applicationContext,
            onSuccess = { deleted -> mainHandler.post { result.success(deleted) } },
            onFailure = { error ->
                mainHandler.post {
                    result.error(
                        "native_clear_failed",
                        safeErrorMessage("Native track data could not be cleared.", error),
                        null,
                    )
                }
            },
        ) { store ->
            store.deleteTrack(trackId).also { stateStore.clearSteps(trackId) }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun deleteDownloadExport(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val directoryName = safeExportPart(arguments?.get("directoryName") as? String)
            ?: "flutter_background_location"
        val fileName = safeExportPart(arguments?.get("fileName") as? String)
        if (fileName == null) {
            result.error("invalid_export", "Delete requires fileName.", null)
            return
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val relativePath = "${Environment.DIRECTORY_DOWNLOADS}/$directoryName/"
                val deleted = applicationContext.contentResolver.delete(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                    "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ?",
                    arrayOf(fileName, relativePath),
                )
                // False says that the file is still there, as on Android 9.
                result.success(deleted > 0 || !isStillThere(ExportPlace.of(relativePath, fileName)))
            } else {
                if (!hasLegacyPublicExportPermission()) {
                    result.error(
                        "export_storage_permission_required",
                        "Deleting exports from public Downloads on Android 9 and lower requires WRITE_EXTERNAL_STORAGE.",
                        mapOf("apiLevel" to Build.VERSION.SDK_INT),
                    )
                    return
                }
                val file = File(
                    File(
                        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                        directoryName,
                    ),
                    fileName,
                )
                result.success(!file.exists() || file.delete())
            }
        } catch (error: Throwable) {
            result.error(
                "delete_export_failed",
                safeErrorMessage("Could not delete the export file.", error),
                null,
            )
        }
    }

    private fun hasLegacyPublicExportPermission(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ||
            ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.WRITE_EXTERNAL_STORAGE,
            ) == PackageManager.PERMISSION_GRANTED

    /**
     * MediaStore shows the app only its own files. For a name that any other
     * file has the system would add a number of its own, on some phones behind
     * the extension ("walk.gpx (1)"), so the folder is looked at as well.
     */
    private fun uniqueMediaStoreExportName(relativePath: String, requestedName: String): String {
        val resolver = applicationContext.contentResolver
        return ExportPlace.freeName(requestedName) { name ->
            mediaStoreExportExists(resolver, "$relativePath/", name) ||
                isStillThere(ExportPlace.of(relativePath, name))
        }
    }

    private fun mediaStoreExportExists(
        resolver: android.content.ContentResolver,
        relativePath: String,
        displayName: String,
    ): Boolean {
        resolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ?",
            arrayOf(displayName, relativePath),
            null,
        )?.use { cursor ->
            return cursor.moveToFirst()
        }
        return false
    }

    private fun safeExportPart(value: String?): String? {
        val trimmed = value?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val name = File(trimmed).name
        if (name == "." || name == ".." || name.contains(File.separatorChar)) return null
        return name.replace(Regex("""[\\/:*?"<>|\u0000-\u001F]"""), "_")
    }

    private fun uniqueExportFile(directory: File, requestedName: String): File =
        File(directory, ExportPlace.freeName(requestedName) { File(directory, it).exists() })

    private fun initialize(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        DiagnosticsMode.apply(applicationContext, arguments?.get("recordingDetail"))
        val configuration = TrackingConfiguration.fromMap(arguments?.get("config") as? Map<*, *>)
        createNotificationChannel(configuration)
        // Posted by a process that has ended, and nothing goes on by itself as
        // it says. A service on its way posts it again while nobody looks.
        if (!LocationTrackingService.isServiceAliveNow) {
            RecordingAlert.clearWaiting(applicationContext)
        }
        stateStore.emitCurrentStatus()
        result.success(stateStore.statusMap())
    }

    private fun startTracking(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val trackId = arguments?.get("trackId") as? String
        if (trackId.isNullOrBlank()) {
            result.error("invalid_track_id", "startTracking requires a non-empty trackId.", null)
            return
        }
        if (!access.hasForegroundLocation) {
            result.error(
                "location_permission_denied",
                "Foreground location permission is required before tracking starts.",
                permissionStatus(),
            )
            return
        }
        if (!notificationsGranted()) {
            result.error(
                "notification_permission_denied",
                "Notification permission is required for visible background tracking.",
                permissionStatus(),
            )
            return
        }
        if (!access.locationServicesEnabled) {
            result.error("location_services_disabled", "Location services are disabled.", null)
            return
        }

        val configuration = TrackingConfiguration.fromMap(arguments["config"] as? Map<*, *>)
        val accepted = PendingLocationCoordinator.diagnose(
            applicationContext,
            performMaintenance = false,
            repairDamaged = true,
        ) { diagnostic ->
            mainHandler.post {
                if (diagnostic["healthy"] != true) {
                    result.error(
                        "native_journal_unavailable",
                        "The native location journal could not be prepared.",
                        diagnostic,
                    )
                    return@post
                }
                startTrackingAfterJournalReady(trackId, configuration, result)
            }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun startTrackingAfterJournalReady(
        trackId: String,
        configuration: TrackingConfiguration,
        result: MethodChannel.Result,
    ) {
        val existingTrackId = stateStore.activeTrackId
        if (existingTrackId != null && existingTrackId != trackId && stateStore.state != TrackingStateStore.STATE_IDLE) {
            if (!stateStore.isActuallyTracking()) {
                stateStore.stop("stale_native_session_replaced")
            } else {
                result.error(
                    "tracking_already_active",
                    "The active native track must be stopped before a different track starts.",
                    redactedCommandState(),
                )
                return
            }
        }

        createNotificationChannel(configuration)
        try {
            stateStore.begin(trackId, configuration)
            stateStore.emitCurrentStatus()
        } catch (error: Exception) {
            result.error(
                "native_state_persistence_failed",
                safeErrorMessage("The native tracking state could not be persisted.", error),
                redactedCommandState(),
            )
            return
        }
        val intent = Intent(applicationContext, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_START
            putExtra(LocationTrackingService.EXTRA_TRACK_ID, trackId)
            putExtra(LocationTrackingService.EXTRA_CONFIGURATION, configuration.toJson())
        }
        if (!startForegroundService(intent, result)) return
        result.success(stateStore.statusMap())
    }

    private fun pauseTracking(call: MethodCall, result: MethodChannel.Result) {
        if (stateStore.isPaused) {
            result.success(stateStore.statusMap())
            return
        }
        val activeTrackId = stateStore.activeTrackId
        if (activeTrackId == null) {
            result.error("no_active_track", "There is no active track to pause.", null)
            return
        }
        val requestedTrackId = (call.arguments as? Map<*, *>)?.get("trackId") as? String
        if (requestedTrackId != null && requestedTrackId != activeTrackId) {
            result.error("track_mismatch", "The requested track is not active.", redactedCommandState())
            return
        }
        if (hasNoCapturingService()) {
            runCatching { stateStore.endUnflushedSteps() }
            stateStore.pause()
            CaptureWatchdog.cancel(applicationContext, stateStore)
            RecordingAlert.clearStopped(applicationContext)
            RecordingAlert.clearWaiting(applicationContext)
            stateStore.emitCurrentStatus()
            result.success(stateStore.statusMap())
            return
        }

        stateStore.markState(TrackingStateStore.STATE_STOPPING, stateStore.profile)
        stateStore.emitCurrentStatus()
        val intent = Intent(applicationContext, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_PAUSE
        }
        if (!startForegroundService(intent, result)) return
        result.success(stateStore.statusMap())
    }

    private fun resumeTracking(call: MethodCall, result: MethodChannel.Result) {
        // A route resumed without access waits for it in the service, which
        // Android 14 does not start without any location permission.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            !access.hasForegroundLocation
        ) {
            result.error(
                "location_permission_denied",
                "Foreground location permission is required before tracking resumes.",
                permissionStatus(),
            )
            return
        }
        if (!notificationsGranted()) {
            result.error(
                "notification_permission_denied",
                "Notification permission is required for visible background tracking.",
                permissionStatus(),
            )
            return
        }

        val arguments = call.arguments as? Map<*, *>
        val requestedTrackId = arguments?.get("trackId") as? String
        val persistedTrackId = stateStore.activeTrackId
        val trackId = requestedTrackId?.takeIf { it.isNotBlank() } ?: persistedTrackId
        if (trackId == null) {
            result.error("no_paused_track", "There is no paused track to resume.", null)
            return
        }
        if (persistedTrackId != null && requestedTrackId != null && persistedTrackId != requestedTrackId) {
            result.error(
                "track_mismatch",
                "The requested track does not match the paused track.",
                redactedCommandState(),
            )
            return
        }

        val configurationMap = arguments?.get("config") as? Map<*, *>
        val configuration = if (configurationMap == null) {
            stateStore.configuration
        } else {
            TrackingConfiguration.fromMap(configurationMap)
        }
        createNotificationChannel(configuration)
        if (persistedTrackId == null) {
            stateStore.begin(trackId, configuration)
        } else {
            stateStore.resume()
        }
        stateStore.emitCurrentStatus()

        val intent = Intent(applicationContext, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_RESUME
            putExtra(LocationTrackingService.EXTRA_TRACK_ID, trackId)
            putExtra(LocationTrackingService.EXTRA_CONFIGURATION, configuration.toJson())
        }
        if (!startForegroundService(intent, result)) return
        result.success(stateStore.statusMap())
    }

    private fun stopTracking(call: MethodCall, result: MethodChannel.Result) {
        if (stateStore.activeTrackId == null) {
            stopWithoutService((call.arguments as? Map<*, *>)?.get("reason") as? String, result)
            return
        }

        val arguments = call.arguments as? Map<*, *>
        val requestedTrackId = arguments?.get("trackId") as? String
        if (requestedTrackId != null && requestedTrackId != stateStore.activeTrackId) {
            result.error("track_mismatch", "The requested track is not active.", redactedCommandState())
            return
        }
        val reason = arguments?.get("reason") as? String
            ?: "user_stopped"

        // A paused route has no running LocationTrackingService. Completing it
        // is a persisted state transition and must not start an idle foreground
        // service merely to stop it again.
        if (stateStore.isPaused || hasNoCapturingService()) {
            runCatching { stateStore.endUnflushedSteps() }
            stopWithoutService(reason, result)
            return
        }

        stateStore.markState(TrackingStateStore.STATE_STOPPING, stateStore.profile)
        stateStore.emitCurrentStatus()
        val intent = Intent(applicationContext, LocationTrackingService::class.java).apply {
            action = LocationTrackingService.ACTION_STOP
            putExtra(LocationTrackingService.EXTRA_STOP_REASON, reason)
        }
        if (!startForegroundService(intent, result)) return
        result.success(stateStore.statusMap())
    }

    private fun stopWithoutService(reason: String?, result: MethodChannel.Result) {
        stateStore.stop(reason)
        CaptureWatchdog.cancel(applicationContext, stateStore)
        RecordingAlert.clear(applicationContext)
        stateStore.emitCurrentStatus()
        result.success(stateStore.statusMap())
    }

    /**
     * Whether no service is left to carry out a pause or stop: its process
     * died, or Android refused to restart it. Starting a location service
     * only to end it would be refused as well once location access is gone,
     * and left the session failed and every later route blocked.
     */
    private fun hasNoCapturingService(): Boolean =
        !LocationTrackingService.isServiceAliveNow && !stateStore.isActuallyTracking()

    private fun updateConfig(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val trackId = arguments?.get("trackId") as? String
        if (trackId.isNullOrBlank() || trackId != stateStore.activeTrackId) {
            result.error(
                "track_mismatch",
                "The requested track is not active or paused.",
                redactedCommandState(),
            )
            return
        }
        val configuration = TrackingConfiguration.fromMap(arguments["config"] as? Map<*, *>)
        stateStore.updateConfiguration(configuration)
        createNotificationChannel(configuration)

        if (stateStore.trackingEnabled && !stateStore.isPaused) {
            val intent = Intent(applicationContext, LocationTrackingService::class.java).apply {
                action = LocationTrackingService.ACTION_UPDATE_CONFIG
                putExtra(LocationTrackingService.EXTRA_TRACK_ID, trackId)
                putExtra(LocationTrackingService.EXTRA_CONFIGURATION, configuration.toJson())
            }
            if (!startForegroundService(intent, result)) return
        }
        stateStore.emitCurrentStatus()
        result.success(stateStore.statusMap())
    }

    private fun startForegroundService(intent: Intent, result: MethodChannel.Result): Boolean {
        return try {
            ContextCompat.startForegroundService(applicationContext, intent)
            true
        } catch (error: Exception) {
            // A service that records or waits takes the command all the same.
            if (LocationTrackingService.deliver(intent)) return true
            val message = safeErrorMessage("Android rejected the foreground-service start.", error)
            // The route keeps a new configuration for the next time it records.
            if (intent.action != LocationTrackingService.ACTION_UPDATE_CONFIG) stateStore.fail(message)
            stateStore.emitCurrentStatus()
            result.error("foreground_service_start_failed", message, permissionStatus())
            false
        }
    }

    private fun pendingLocations(result: MethodChannel.Result) {
        val accepted = PendingLocationCoordinator.execute(
            applicationContext,
            onFailure = { error ->
                mainHandler.post {
                    result.error(
                        "pending_locations_unavailable",
                        safeErrorMessage("The native pending-location queue could not be read.", error),
                        null,
                    )
                }
            },
        ) { store ->
            val pending = store.pending()
            mainHandler.post { result.success(pending) }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun pendingLocationsPage(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        val cursor = arguments["cursor"] as? String
        val maxRecords = (arguments["maxRecords"] as? Number)?.toInt() ?: 100
        val maxEncodedBytes =
            (arguments["maxEncodedBytes"] as? Number)?.toInt() ?: (256 * 1024)
        val accepted = PendingLocationCoordinator.execute(
            applicationContext,
            onFailure = { error ->
                mainHandler.post {
                    result.error(
                        if (error is PendingLocationCursorException) {
                            "native_journal_cursor_invalid"
                        } else {
                            "pending_locations_unavailable"
                        },
                        safeErrorMessage("The native pending-location queue could not be read.", error),
                        null,
                    )
                }
            },
        ) { store ->
            val page = store.page(
                cursor = cursor,
                maxRecords = maxRecords,
                maxEncodedBytes = maxEncodedBytes,
            )
            mainHandler.post { result.success(page.toMap()) }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun nativeJournalDiagnostic(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        val performMaintenance = arguments["performMaintenance"] as? Boolean ?: false
        val accepted = PendingLocationCoordinator.diagnose(
            applicationContext,
            performMaintenance = performMaintenance,
        ) { diagnostic ->
            mainHandler.post { result.success(diagnostic) }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    /** How many fixes of a route the journal was given, per capture generation. */
    private fun journaledFixCounts(call: MethodCall, result: MethodChannel.Result) {
        val trackId = (call.arguments as? Map<*, *>)?.get("trackId") as? String
        if (trackId.isNullOrBlank()) {
            result.error("invalid_track_id", "getJournaledFixCounts requires a trackId.", null)
            return
        }
        val accepted = PendingLocationCoordinator.executeForResult(
            context = applicationContext,
            onSuccess = { counts -> mainHandler.post { result.success(counts) } },
            onFailure = { error ->
                mainHandler.post {
                    result.error(
                        "pending_locations_unavailable",
                        safeErrorMessage("The native fix counts could not be read.", error),
                        null,
                    )
                }
            },
        ) { store ->
            store.fixCounts(trackId)
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun acknowledgeLocations(call: MethodCall, result: MethodChannel.Result) {
        val values = (call.arguments as? Map<*, *>)?.get("eventIds") as? List<*>
        val eventIds = values?.filterIsInstance<String>().orEmpty()
        val accepted = PendingLocationCoordinator.execute(
            applicationContext,
            onFailure = { error ->
                mainHandler.post {
                    result.error(
                        "pending_location_ack_failed",
                        safeErrorMessage("Pending locations could not be acknowledged.", error),
                        null,
                    )
                }
            },
        ) { store ->
            val acknowledged = store.acknowledge(eventIds)
            val pendingCount = store.count()
            val journalFill = store.fill()
            mainHandler.post {
                RecordingAlert.onJournalFill(applicationContext, journalFill)
                result.success(
                    mapOf(
                        "acknowledged" to acknowledged,
                        "pendingCount" to pendingCount,
                    ),
                )
            }
        }
        if (!accepted) {
            result.error(
                "pending_location_backpressure",
                "The native pending-location worker is overloaded.",
                null,
            )
        }
    }

    private fun acknowledgePendingUserAction(call: MethodCall, result: MethodChannel.Result) {
        val actionId = (call.arguments as? Map<*, *>)?.get("actionId") as? String
        if (actionId.isNullOrBlank()) {
            result.error(
                "invalid_action_id",
                "acknowledgePendingUserAction requires a non-empty actionId.",
                redactedCommandState(),
            )
            return
        }

        val acknowledged = stateStore.acknowledgePendingUserAction(actionId)
        stateStore.emitCurrentStatus()
        result.success(
            linkedMapOf(
                "acknowledged" to acknowledged,
                "pendingUserAction" to stateStore.pendingUserAction(),
            ),
        )
    }

    private fun requestPermissions(call: MethodCall, result: MethodChannel.Result) {
        if (pendingPermissionResult != null) {
            result.error("permission_request_in_progress", "Another permission request is active.", null)
            return
        }
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error(
                "activity_unavailable",
                "Permissions must be requested while a Flutter activity is visible.",
                permissionStatus(),
            )
            return
        }

        val arguments = call.arguments as? Map<*, *>
        val options = PermissionRequestOptions(
            location = arguments.boolean("location", true),
            backgroundLocation = arguments.boolean("backgroundLocation", true),
            activityRecognition = arguments.boolean("activityRecognition", true),
            notifications = arguments.boolean("notifications", true),
        )
        pendingPermissionResult = result
        pendingPermissionOptions = options

        val permissions = mutableListOf<String>()
        // With an approximate location granted, Android offers the precise one,
        // and only when both are asked for.
        if (options.location && !access.hasFineLocation) {
            permissions += Manifest.permission.ACCESS_COARSE_LOCATION
            permissions += Manifest.permission.ACCESS_FINE_LOCATION
        }
        if (
            options.activityRecognition &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            !activityRecognitionGranted()
        ) {
            permissions += Manifest.permission.ACTIVITY_RECOGNITION
        }
        if (
            options.notifications &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !notificationsGranted()
        ) {
            permissions += Manifest.permission.POST_NOTIFICATIONS
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && permissions.isNotEmpty()) {
            permissionRequestStage = PermissionRequestStage.INITIAL
            ask(activity, permissions.distinct())
        } else {
            continuePermissionRequest()
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE || pendingPermissionResult == null) return false
        if (permissions.isEmpty()) {
            // Android withdrew the dialog; the user answered nothing.
            askedPermissions = emptyMap()
            finishPermissionRequest()
            return true
        }
        recordAnswers()
        if (permissionRequestStage == PermissionRequestStage.INITIAL) {
            continuePermissionRequest()
        } else {
            finishPermissionRequest()
        }
        return true
    }

    private fun continuePermissionRequest() {
        val activity = activityBinding?.activity
        val options = pendingPermissionOptions
        if (
            activity != null &&
            options?.backgroundLocation == true &&
            canRequestBackgroundLocation() &&
            (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q || !options.location)
        ) {
            // Android 10 shows a dialog, later versions the app's location
            // page in settings, with "Allow all the time". That page opens only
            // for a request of its own, after the host explained it.
            permissionRequestStage = PermissionRequestStage.BACKGROUND
            ask(activity, listOf(Manifest.permission.ACCESS_BACKGROUND_LOCATION))
            return
        }
        finishPermissionRequest()
    }

    private fun ask(activity: Activity, permissions: List<String>) {
        askedPermissions = permissions.associateWith {
            ActivityCompat.shouldShowRequestPermissionRationale(activity, it)
        }
        askedAt = SystemClock.elapsedRealtime()
        ActivityCompat.requestPermissions(
            activity,
            permissions.toTypedArray(),
            PERMISSION_REQUEST_CODE,
        )
    }

    private fun recordAnswers() {
        val activity = activityBinding?.activity ?: return
        val answeredAfterMs = SystemClock.elapsedRealtime() - askedAt
        for ((permission, rationaleBefore) in askedPermissions) {
            permissionDenials.record(
                permission = permission,
                granted = isGranted(permission),
                rationaleBefore = rationaleBefore,
                rationaleAfter =
                    ActivityCompat.shouldShowRequestPermissionRationale(activity, permission),
                answeredAfterMs = answeredAfterMs,
            )
        }
        askedPermissions = emptyMap()
    }

    private fun isGranted(permission: String): Boolean =
        ContextCompat.checkSelfPermission(applicationContext, permission) ==
            PackageManager.PERMISSION_GRANTED

    /** Whether only system settings can still grant [permission]. */
    private fun needsSettings(permission: String): Boolean {
        if (isGranted(permission)) {
            permissionDenials.forget(permission)
            return false
        }
        val rationale = activityBinding?.activity?.let {
            ActivityCompat.shouldShowRequestPermissionRationale(it, permission)
        }
        return permissionDenials.isFinal(permission, rationale)
    }

    private fun canRequestBackgroundLocation(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            access.hasForegroundLocation &&
            !access.hasBackgroundLocation &&
            !needsSettings(Manifest.permission.ACCESS_BACKGROUND_LOCATION)

    /** Whether Android can still ask "Change to precise location?". */
    private fun canRequestPreciseLocation(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            access.hasForegroundLocation &&
            !access.hasFineLocation &&
            !needsSettings(Manifest.permission.ACCESS_FINE_LOCATION)

    private fun finishPermissionRequest() {
        val result = pendingPermissionResult
        pendingPermissionResult = null
        pendingPermissionOptions = null
        permissionRequestStage = PermissionRequestStage.NONE
        result?.success(permissionStatus())
        LocationTrackingService.reviewAccess()
    }

    private fun permissionStatus(): Map<String, Any?> {
        val foregroundGranted = access.hasForegroundLocation
        val backgroundGranted = access.hasBackgroundLocation
        val locationServicesEnabled = access.locationServicesEnabled
        val locationStatus = when {
            backgroundGranted -> "always"
            foregroundGranted -> "whileInUse"
            needsSettings(Manifest.permission.ACCESS_FINE_LOCATION) -> "deniedForever"
            else -> "denied"
        }
        val canRequestBackground = canRequestBackgroundLocation()
        val backgroundNeedsSettings =
            foregroundGranted && !backgroundGranted && !canRequestBackground

        return linkedMapOf(
            "platform" to "android",
            "location" to locationStatus,
            "foregroundLocation" to foregroundGranted,
            "backgroundLocation" to backgroundGranted,
            "preciseLocation" to access.hasFineLocation,
            "canRequestPreciseLocation" to canRequestPreciseLocation(),
            "locationServicesEnabled" to locationServicesEnabled,
            "locationServiceEnabled" to locationServicesEnabled,
            "backgroundRestricted" to access.isBackgroundRestricted,
            "batterySaverStopsLocation" to access.batterySaverStopsLocation,
            "activityRecognition" to activityRecognitionGranted(),
            "activityRecognitionGranted" to activityRecognitionGranted(),
            "notifications" to notificationsGranted(),
            "notificationGranted" to notificationsGranted(),
            // A start without it is refused; the recording must stay visible.
            "notificationRequired" to true,
            "canRequestBackground" to canRequestBackground,
            "backgroundSettingsRequired" to backgroundNeedsSettings,
            "requiresSettings" to (backgroundNeedsSettings || locationStatus == "deniedForever"),
            "notificationRequiresSettings" to (
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    needsSettings(Manifest.permission.POST_NOTIFICATIONS)
                ),
            "activityRequiresSettings" to (
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                    needsSettings(Manifest.permission.ACTIVITY_RECOGNITION)
                ),
            "mockDetectionAvailable" to TrackingStateStore.MOCK_DETECTION_AVAILABLE,
        )
    }

    private fun capabilities(): Map<String, Any?> = linkedMapOf(
        "platform" to "android",
        "backgroundTracking" to true,
        "activityRecognition" to activityRecognitionSupported(),
        "mockDetectionAvailable" to TrackingStateStore.MOCK_DETECTION_AVAILABLE,
        "mockDetection" to TrackingStateStore.MOCK_DETECTION_AVAILABLE,
        "mockDetectionSignal" to "platformSignal",
        "pauseResume" to true,
        "adaptiveSampling" to true,
        "terminatedRecovery" to true,
        "rebootRestartBestEffort" to true,
        "durablePendingLocations" to true,
        "durablePendingUserActions" to true,
        "minApi" to 21,
    )

    /**
     * Activity Recognition runs inside Google Play services, so devices without
     * current Play services cannot classify activity. Permission is reported
     * separately as `activityRecognitionGranted`.
     */
    private fun activityRecognitionSupported(): Boolean =
        try {
            GoogleApiAvailability.getInstance()
                .isGooglePlayServicesAvailable(applicationContext) == ConnectionResult.SUCCESS
        } catch (_: Throwable) {
            false
        }

    private fun protocolInfo(): Map<String, Any?> {
        val stepCounterPresent = StepCounter.isAvailable(applicationContext)
        return linkedMapOf(
            "version" to 2,
            "capabilityCodes" to protocolCapabilityCodes(stepCounterPresent),
        )
    }

    private fun protocolCapabilityCodes(stepCounterPresent: Boolean): List<String> =
        listOfNotNull(
            "location_settings",
            "battery_optimization_settings",
            "shared_pending_location_coordinator",
            "checked_lifecycle_persistence",
            "paused_stop_expected_track",
            "legacy_public_export_permission_gate",
            "staged_permission_requests",
            "active_prerequisite_monitor",
            "paged_journal",
            "byte_bounded_journal",
            "native_journal_diagnostics",
            "streaming_export_v2",
            "track_scoped_native_clear",
            "command_lease",
            "normalized_location_validity",
            "journal_nested_json_payload",
            "listen_replay_control",
            "status_fix_echo_control",
            "stationary_policy_v2",
            "step_count".takeIf { stepCounterPresent },
            // `stepCoverage` on fixes and status, `stepFinal` in status.
            "step_count_coverage".takeIf { stepCounterPresent },
            "step_counter_diagnostics",
            // `activityReadings` and `profileTransitions` on each journaled fix.
            "journaled_decision_inputs",
            // A fix's profile fields name the profile in effect when it was captured.
            "profile_stamp_at_capture",
            // `samplingPolicyVersion` 2: an unfiltered 1 Hz moving stream, sampled.
            "fix_sampling_v2",
            // `samplingPolicyVersion` 3: stops that need less energy.
            "stop_sampling_v3",
            // `recordingDetail` with `initialize`: clean keeps no diagnostics.
            "recording_detail_mode",
            // `prepareRouteDatabase` and `applyRouteDatabaseBackup`.
            "route_backup_control",
            // `prepareRouteDatabase` with `detailed`: where the file lies, and why.
            "route_database_status",
            // `checkRouteDatabase` and `setAsideRouteDatabase`; preparing it checks too.
            "route_database_check",
            // `routeDatabaseClosing`: a database deleted while Dart uses it is kept.
            "route_database_closing",
            // `getStorageReport`: what is free, and the size of the exports.
            "storage_report",
            // `captureBlocker` in status, `captureBlockedBy` on fixes: the
            // route waits while the phone withholds location.
            "capture_blocker",
            // `getJournaledFixCounts`.
            "journaled_fix_counts",
            // `getDeviceReport`.
            "device_report",
            // `holdProcessor` and `releaseProcessor` around an upload.
            "processor_hold",
            // `clearRecordingDays`: the support report's days go with a person.
            "recording_days_clear",
            "unfinished_export_deletion",
        )

    /** Keeps the phone awake for one upload while a route records; null when none does. */
    private fun holdProcessor(): Int? {
        val work = LocationTrackingService.beginUpload() ?: return null
        lastUpload += 1
        uploads[lastUpload] = work
        return lastUpload
    }

    /** What a support report says about the phone. No identifiers. */
    private fun deviceReport(): Map<String, Any?> {
        val lastExit = ProcessExits.recent(applicationContext).firstOrNull()
        val measured = applicationContext.getSharedPreferences(
            CaptureMeter.PREFERENCES_NAME,
            Context.MODE_PRIVATE,
        )
        return linkedMapOf(
            "platform" to "android",
            "osVersion" to Build.VERSION.RELEASE,
            "apiLevel" to Build.VERSION.SDK_INT,
            "manufacturer" to Build.MANUFACTURER,
            "model" to Build.MODEL,
            "lastExitReason" to lastExit?.let { ProcessExits.name(it.reason) },
            "lastExitAt" to lastExit?.at,
            "processorHeldBecause" to CaptureProcessor.foundOut(measured),
            "recordingDays" to CaptureMeter.stored(measured).map { it.toMap() },
        )
    }

    private fun batteryOptimizationStatus(): Map<String, Any?> = linkedMapOf(
        "supported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M),
        "isIgnoringBatteryOptimizations" to
            TrackingStateStore.isBatteryOptimizationIgnored(applicationContext),
        "packageName" to applicationContext.packageName,
    )

    private fun openAppSettings(result: MethodChannel.Result) {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${applicationContext.packageName}"),
        )
        launchSettingsIntent(intent, result)
    }

    private fun openSettings(action: String, result: MethodChannel.Result) {
        launchSettingsIntent(Intent(action), result)
    }

    private fun launchSettingsIntent(intent: Intent, result: MethodChannel.Result) {
        try {
            val activity = activityBinding?.activity
            if (activity != null) {
                activity.startActivity(intent)
            } else {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                applicationContext.startActivity(intent)
            }
            result.success(true)
        } catch (error: Exception) {
            result.error(
                "settings_unavailable",
                safeErrorMessage("The requested settings screen could not be opened.", error),
                null,
            )
        }
    }

    private fun createNotificationChannel(configuration: TrackingConfiguration) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.createNotificationChannel(
            NotificationChannel(
                configuration.notificationChannelId,
                configuration.notificationChannelName,
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = configuration.notificationChannelDescription
                setShowBadge(false)
            },
        )
    }

    private fun activityRecognitionGranted(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.ACTIVITY_RECOGNITION,
            ) == PackageManager.PERMISSION_GRANTED

    private fun notificationsGranted(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED

    private fun attachActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    private fun detachActivity() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        if (pendingPermissionResult != null) {
            pendingPermissionResult?.error(
                "activity_detached",
                "The activity detached before the permission request completed.",
                permissionStatus(),
            )
            pendingPermissionResult = null
            pendingPermissionOptions = null
            permissionRequestStage = PermissionRequestStage.NONE
        }
    }

    private data class PermissionRequestOptions(
        val location: Boolean,
        val backgroundLocation: Boolean,
        val activityRecognition: Boolean,
        val notifications: Boolean,
    )

    private data class ActiveExport(
        val handleId: String,
        var output: OutputStream?,
        val contentUri: Uri?,
        val temporaryFile: File?,
        val destinationFile: File?,
        val displayName: String,
        val mimeType: String,
        val displayPath: String?,
        val userVisible: Boolean,
        var committed: Boolean = false,
        /** Where the system keeps the file; the name it was asked for until then. */
        var place: ExportPlace? = null,
    ) {
        fun destinationMap(): Map<String, Any?> = linkedMapOf(
            "displayName" to (place?.displayName ?: displayName),
            "mimeType" to mimeType,
            "contentUri" to contentUri?.toString(),
            "localFilePath" to destinationFile?.absolutePath,
            "displayPath" to (place?.displayPath ?: displayPath),
            "userVisible" to userVisible,
        )
    }

    private enum class PermissionRequestStage { NONE, INITIAL, BACKGROUND }

    companion object {
        const val METHOD_CHANNEL = "flutter_background_location/methods"
        const val LOCATION_EVENT_CHANNEL = "flutter_background_location/location"
        const val ACTIVITY_EVENT_CHANNEL = "flutter_background_location/activity"
        const val STATUS_EVENT_CHANNEL = "flutter_background_location/status"
        private const val PERMISSION_REQUEST_CODE = 45_101
        private const val MAX_EXPORT_CHUNK_BYTES = 1024 * 1024

        private fun Map<*, *>?.boolean(key: String, fallback: Boolean): Boolean =
            this?.get(key) as? Boolean ?: fallback
    }
}

private enum class StreamKind { LOCATION, ACTIVITY, STATUS }

private const val REPLAY_PAGE_RECORDS = 100
private const val REPLAY_PAGE_BYTES = 256 * 1024

private class TrackingStreamHandler(
    private val kind: StreamKind,
    private val currentStatus: () -> Map<String, Any?>,
    private val context: Context? = null,
) : EventChannel.StreamHandler {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var replayGeneration = 0
    private var replayInProgress = false
    private val bufferedLocations = ArrayList<Map<String, Any?>>()
    private val listener: (Map<String, Any?>) -> Unit = { event ->
        if (kind == StreamKind.LOCATION && replayInProgress) {
            bufferedLocations += event
        } else {
            eventSink?.success(event)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        dispose()
        eventSink = events
        when (kind) {
            StreamKind.LOCATION -> {
                val replayContext = context
                // Dart that drains the journal by pages asks for no replay;
                // replaying the whole backlog here would decode and post it
                // twice (`listen_replay_control`).
                val replay = (arguments as? Map<*, *>)?.get("replayOnListen") as? String
                if (replayContext == null || replay == "none") {
                    TrackingEventBus.addLocationListener(listener)
                } else {
                    replayInProgress = true
                    bufferedLocations.clear()
                    val generation = ++replayGeneration
                    TrackingEventBus.addLocationListener(listener)
                    // Touched only on the main thread.
                    val emittedIds = HashSet<String>()
                    fun emit(event: Map<String, Any?>) {
                        val eventId = event["eventId"] as? String
                        if (eventId == null || emittedIds.add(eventId)) events.success(event)
                    }
                    val accepted = PendingLocationCoordinator.execute(
                        replayContext,
                        onFailure = { error ->
                            mainHandler.post {
                                if (generation != replayGeneration || eventSink !== events) return@post
                                val live = bufferedLocations.toList()
                                bufferedLocations.clear()
                                replayInProgress = false
                                events.error(
                                    "pending_location_replay_failed",
                                    safeErrorMessage("Pending locations could not be replayed.", error),
                                    null,
                                )
                                live.forEach(events::success)
                            }
                        },
                    ) { store ->
                        // Post the backlog page by page so a long journal never
                        // becomes one main-thread burst.
                        var cursor: String? = null
                        do {
                            val page = store.page(
                                cursor = cursor,
                                maxRecords = REPLAY_PAGE_RECORDS,
                                maxEncodedBytes = REPLAY_PAGE_BYTES,
                            )
                            val replayed = page.events
                            mainHandler.post {
                                if (generation != replayGeneration || eventSink !== events) return@post
                                replayed.forEach(::emit)
                            }
                            cursor = page.nextCursor
                        } while (page.hasMore && cursor != null)
                        mainHandler.post {
                            if (generation != replayGeneration || eventSink !== events) return@post
                            val live = bufferedLocations.toList()
                            bufferedLocations.clear()
                            replayInProgress = false
                            live.forEach(::emit)
                        }
                    }
                    if (!accepted) {
                        replayInProgress = false
                        events.error(
                            "pending_location_backpressure",
                            "The native pending-location worker is overloaded.",
                            null,
                        )
                    }
                }
            }
            StreamKind.ACTIVITY -> TrackingEventBus.addActivityListener(listener)
            StreamKind.STATUS -> {
                TrackingEventBus.addStatusListener(listener)
                events.success(currentStatus())
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        dispose()
    }

    /** Sends an error instead of an event. Main thread only. */
    fun fail(code: String, message: String) {
        eventSink?.error(code, message, null)
    }

    fun dispose() {
        replayGeneration += 1
        replayInProgress = false
        bufferedLocations.clear()
        when (kind) {
            StreamKind.LOCATION -> TrackingEventBus.removeLocationListener(listener)
            StreamKind.ACTIVITY -> TrackingEventBus.removeActivityListener(listener)
            StreamKind.STATUS -> TrackingEventBus.removeStatusListener(listener)
        }
        eventSink = null
    }
}

/**
 * Developer-facing failure text that names the exception type but never echoes
 * the platform message, which can carry paths, content URIs, journal payload
 * fragments, or identifiers.
 */
private fun safeErrorMessage(summary: String, error: Throwable): String {
    val type = error.javaClass.simpleName.takeIf { it.isNotBlank() } ?: "Exception"
    return "$summary ($type)"
}
