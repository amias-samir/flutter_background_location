part of 'sqlite_track_repository.dart';

/// Stores the fixes of one transaction.
///
/// Every statement on its own is a trip to the phone's side of sqflite. So
/// what a fix writes is collected and sent together ([_send]), and what the
/// next fix needs to know stays in memory ([_RouteInMemory]). What every fix
/// changes again, such as the route's distance, is written once for all fixes
/// sent together ([_Growth]), and the summary once, at the end ([finish]). The
/// rows do not depend on how many fixes a transaction stores.
final class _PointAppender {
  _PointAppender(
    this._repository,
    this._transaction, {
    this.returnsStops = false,
  }) : contexts = _repository._contexts.within();

  static String _timestamp(DateTime value) =>
      SqliteTrackRepository._timestamp(value);

  /// The most fixes sent to SQLite at once.
  static const _mostFixes = 100;

  final SqliteTrackRepository _repository;
  final Transaction _transaction;

  /// Whether the result of an append names the stop it extended, which takes
  /// one more read.
  final bool returnsStops;

  /// What this transaction creates. The repository remembers it once it is
  /// committed.
  final CaptureContexts contexts;
  final Set<String> summaryRows = <String>{};

  _RouteInMemory? _route;
  Batch? _batch;
  var _fixesInBatch = 0;

  /// Events known not to be stored yet.
  final Set<(String, String)> _absent = <(String, String)>{};

  /// What [append] writes, in order.
  Batch get _writes => _batch ??= _transaction.batch();

  /// The route that records, as the transaction leaves it, when it was asked
  /// for.
  Track? get activeTrack {
    final route = _route;
    return route != null && route.isActiveOne ? route.track : null;
  }

  /// Sends what was collected, before anything reads it.
  Future<void> _send() async {
    _writeGrowth();
    final batch = _batch;
    _batch = null;
    _fixesInBatch = 0;
    if (batch != null) await batch.commit(noResult: true);
  }

  /// Adds what the fixes collected so far change in the rows above them.
  void _writeGrowth() {
    final route = _route;
    final growth = route?.growth;
    if (route == null || growth == null) return;
    route.growth = null;
    for (final change in growth.steps.values) {
      change.write(_writes);
    }
    if (growth.newestAtStop case final newest?) {
      final (sql, arguments) = SqliteTrackRepository._extendStop(
        newest,
        growth.atStop,
        growth.atStopStoredAt!,
      );
      _writes.rawUpdate(sql, arguments);
    }
    if (growth.accepted + growth.rejected == 0) return;
    final row = route.row;
    _writes.update(
      'tracks',
      <String, Object?>{
        for (final column in _Growth.trackColumns) column: row[column],
      },
      where: 'id = ?',
      whereArgs: <Object?>[route.id],
    );
    // One addition after the other, as if each fix had been stored alone:
    // another order of adding would round differently.
    final distances = growth.distances;
    final added = List<Object?>.filled(
      distances.length <= 1 ? 1 : _mostFixes,
      0.0,
    )..setAll(0, distances);
    final plus = ' + ?' * added.length;
    if (growth.first case final first?) {
      final last = growth.last!;
      _writes.rawUpdate(
        '''
        UPDATE track_segments
        SET start_sequence = COALESCE(start_sequence, ?),
            end_sequence = ?,
            start_point_id = COALESCE(start_point_id, ?),
            end_point_id = ?,
            distance_m = distance_m$plus,
            accepted_point_count = accepted_point_count + ?,
            updated_at = ?
        WHERE id = ?
        ''',
        <Object?>[
          first.sequence,
          last.sequence,
          first.id,
          last.id,
          ...added,
          growth.accepted,
          growth.acceptedAt,
          last.segmentId,
        ],
      );
    }
    _writes.rawUpdate(
      '''
      UPDATE trips
      SET accepted_point_count = accepted_point_count + ?,
          rejected_point_count = rejected_point_count + ?,
          measured_distance_m = measured_distance_m$plus,
          updated_at = ?
      WHERE id = (
        SELECT trip_id FROM trip_legs WHERE track_id = ? LIMIT 1
      )
      ''',
      <Object?>[
        growth.accepted,
        growth.rejected,
        ...added,
        row['updated_at'],
        route.id,
      ],
    );
  }

  /// Sends what was collected and brings the route's totals up to date.
  Future<void> finish() async {
    final route = _route;
    final added = route?.added;
    if (route == null || added == null) return _send();
    route.added = null;
    // Few writes go together with the reads that follow. Many go alone,
    // because SQLite then needs not say what each of them did.
    final few = _fixesInBatch <= _fewFixes;
    if (!few) await _send();
    _writeGrowth();
    final writes = _batch;
    _batch = null;
    _fixesInBatch = 0;
    await RouteSummaryStore.onPointsStored(
      _transaction,
      route.id,
      added,
      summary: route.summary,
      writes: writes,
    );
    // Its counts have changed.
    route.summary = null;
  }

  static const _fewFixes = 5;

  /// Reads at once what the first fix of [trackId] needs, and which of
  /// [eventIds] are stored already.
  Future<void> prepare(
    String trackId,
    List<String> eventIds,
    Set<String> generations,
  ) async {
    final counted = generations.take(_mostGenerations).toList();
    final idChunks = SqliteTrackRepository._boundIdChunks(eventIds).toList();
    final answers = await SqliteQuestion.askAll(_transaction, <SqliteQuestion>[
      SqliteTrackRepository._activeTrackQuestion,
      SqliteTrackRepository._newestPointQuestion(trackId),
      SqliteTrackRepository._newestPointQuestion(trackId, acceptedOnly: true),
      SqliteTrackRepository._epochsQuestion(trackId),
      RouteSummaryStore.summaryQuestion(trackId),
      for (final generation in counted)
        RouteSummaryStore.stepGenerationQuestion(trackId, generation),
      for (final ids in idChunks)
        SqliteQuestion(
          'SELECT native_event_id FROM track_points WHERE track_id = ? '
          "AND native_event_id IN (${List<String>.filled(ids.length, '?').join(',')})",
          <Object?>[trackId, ...ids],
        ),
    ]);
    final [active, newest, accepted, epochs, summary, ...others] = answers;
    final stored = <Object?>{
      for (final rows in others.skip(counted.length))
        for (final row in rows) row['native_event_id'],
    };
    for (final id in eventIds) {
      if (!stored.contains(id)) _absent.add((trackId, id));
    }
    if (active.isEmpty) return;
    final route = _route = _RouteInMemory(active.single, isActiveOne: true);
    if (route.id != trackId) return;
    route
      ..newest = (await contexts.pointsFrom(_transaction, newest)).firstOrNull
      ..newestAccepted =
          (await contexts.pointsFrom(_transaction, accepted)).firstOrNull
      ..knowsNewest = true
      ..epochs = epochs
      ..summary = summary.firstOrNull;
    for (final (index, generation) in counted.indexed) {
      route.generations[generation] = RouteSummaryStore.stepGenerationFrom(
        others[index].firstOrNull,
        generation,
        route.summary,
      );
    }
  }

  /// A batch rarely has fixes of more than one.
  static const _mostGenerations = 3;

  /// The answer for an event that is stored already, or null.
  Future<PointAppendResult?> _duplicateOf(String trackId, String event) async {
    // Known once: the fix is being stored now.
    if (_absent.remove((trackId, event))) return null;
    await _send();
    final existing = await _transaction.query(
      'track_points',
      where: 'track_id = ? AND native_event_id = ?',
      whereArgs: <Object?>[trackId, event],
      limit: 1,
    );
    if (existing.isEmpty) return null;
    final point =
        (await contexts.pointsFrom(_transaction, existing, readings: true))
            .single;
    final gapRows = await _transaction.query(
      'track_continuity_gaps',
      where: 'track_id = ? AND after_point_id = ? '
          'AND review_run_id IS NULL',
      whereArgs: <Object?>[trackId, point.id],
      orderBy: 'continuity_policy_version DESC',
      limit: 1,
    );
    return PointAppendResult(
      point: point,
      segmentId: point.segmentId,
      duplicate: true,
      gap: gapRows.isEmpty
          ? null
          : TrackingContinuityGap.fromDatabase(gapRows.single),
    );
  }

  /// The route a fix goes to. The transaction holds the write lock from its
  /// start (BEGIN IMMEDIATE), so nobody changes the route meanwhile.
  Future<_RouteInMemory?> _open(String trackId) async {
    final known = _route;
    if (known != null && known.id == trackId) return known;
    await finish();
    final rows = await _transaction.query(
      'tracks',
      where: 'id = ?',
      whereArgs: <Object?>[trackId],
      limit: 1,
    );
    return _route = rows.isEmpty ? null : _RouteInMemory(rows.single);
  }

  Future<Track?> findActiveTrack() async {
    if (_route case final route? when route.isActiveOne) return route.track;
    await finish();
    final row = await SqliteTrackRepository._activeTrackRow(_transaction);
    _route = row == null ? null : _RouteInMemory(row, isActiveOne: true);
    return _route?.track;
  }

  /// The newest fix, and the newest the route keeps, without the readings
  /// journaled with them.
  Future<(TrackPoint?, TrackPoint?)> _newestOf(_RouteInMemory route) async {
    if (!route.knowsNewest) {
      final newest = await SqliteTrackRepository._lastRawPoint(
        _transaction,
        route.id,
        contexts,
      );
      route
        ..newest = newest
        // An accepted newest point is also the newest accepted one.
        ..newestAccepted = newest != null && newest.accepted
            ? newest
            : await SqliteTrackRepository._lastAcceptedPoint(
                _transaction,
                route.id,
                contexts,
              )
        ..knowsNewest = true;
    }
    return (route.newest, route.newestAccepted);
  }

  Future<TrackPoint?> findLastRawPoint(String trackId) async {
    final route = await _open(trackId);
    return route == null ? null : (await _newestOf(route)).$1;
  }

  Future<TrackPoint?> findLastAcceptedPoint(
    String trackId, {
    String? segmentId,
  }) async {
    final route = await _open(trackId);
    if (route == null) return null;
    final accepted = (await _newestOf(route)).$2;
    if (segmentId == null || accepted?.segmentId == segmentId) return accepted;
    // The answer stays until the route keeps another fix.
    if (!route.newestInSegment.containsKey(segmentId)) {
      await _send();
      route.newestInSegment[segmentId] =
          await SqliteTrackRepository._lastAcceptedPoint(
        _transaction,
        trackId,
        contexts,
        segmentId: segmentId,
      );
    }
    return route.newestInSegment[segmentId];
  }

  Future<TrackingConfigurationEpoch?> _epochAt(
    _RouteInMemory route,
    int sequence,
  ) async {
    final epochs = route.epochs ??=
        await SqliteTrackRepository._epochsQuestion(route.id).ask(_transaction);
    for (final row in epochs) {
      if ((row['activation_sequence']! as num) <= sequence) {
        return SqliteTrackRepository._parsedEpoch(row);
      }
    }
    return null;
  }

  Future<TrackingConfigurationEpoch?> activeConfigurationEpoch(
    String trackId,
  ) async {
    final route = await _open(trackId);
    return route == null
        ? null
        : await _epochAt(route, route.track.nextSequence);
  }

  /// A capture generation's step count as stored, and the count it goes on
  /// from.
  Future<(Map<String, Object?>?, int?)> _stepsOf(
    _RouteInMemory route,
    String generation,
  ) async {
    if (route.generations[generation] case final known?) return known;
    await finish();
    return route.generations[generation] =
        await RouteSummaryStore.stepGeneration(
      _transaction,
      route.id,
      generation,
    );
  }

  /// Stores one fix and everything that changes with it. Throws without a
  /// recording route, and the transaction then takes everything back.
  Future<PointAppendResult> append(
    PointWriteRequest request,
    TrackingContinuityDecision? continuity,
    TrackStopChange? stop,
  ) async {
    final trackId = request.trackId;
    final sample = request.sample;
    final nativeEventId = sample.eventId;
    if (nativeEventId != null) {
      final stored = await _duplicateOf(trackId, nativeEventId);
      if (stored != null) return stored;
    }
    final route = await _open(trackId);
    final track = route?.track;
    final beforeSegmentId = track?.currentSegmentId;
    if (route == null ||
        track == null ||
        track.status != TrackStatus.active ||
        beforeSegmentId == null) {
      throw StateError('Track is not active: $trackId');
    }
    final sequence = track.nextSequence;
    final (previousRaw, previousAccepted) = await _newestOf(route);
    final epoch = await _epochAt(route, sequence);
    if (epoch == null) {
      throw TrackingStorageException(
        code: 'configuration_epoch_missing',
        message: 'No immutable configuration epoch covers the next point.',
        trackId: trackId,
      );
    }
    final config = epoch.resolvedConfig;
    final stepCount = sample.stepCount;
    final stepGeneration = sample.captureGenerationId ?? '';
    final steps =
        stepCount == null ? null : await _stepsOf(route, stepGeneration);

    final now = _repository._clock();
    final storedAt = _timestamp(now);
    // Summary rows are only ever deleted with their track, so a committed
    // one need not be created again for every fix.
    if (!_repository._summaryRowTracks.contains(trackId) &&
        summaryRows.add(trackId)) {
      await RouteSummaryStore.create(
        _transaction,
        trackId,
        recordsStops: config.captureIntent == RouteCaptureIntent.adaptive &&
            epoch.qualityPolicyVersion >= 3,
        now: now,
      );
    }
    final splits = request.accepted &&
        continuity?.treatment == TrackingGapTreatment.startNewSegment &&
        previousAccepted?.segmentId == beforeSegmentId;
    final segmentId = splits
        ? _split(
            route,
            continuity!,
            at: sample.capturedAt,
            previousRaw: previousRaw,
            previousAccepted: previousAccepted!,
            now: storedAt,
          )
        : beforeSegmentId;

    final connectorDistance = previousAccepted == null
        ? 0.0
        : SqliteTrackRepository._distanceMeters(
            previousAccepted.latitude,
            previousAccepted.longitude,
            sample.latitude,
            sample.longitude,
          );
    final distanceDelta = request.accepted &&
            previousAccepted != null &&
            previousAccepted.segmentId == segmentId &&
            !splits &&
            !(continuity?.excludeConnectorFromMeasuredDistance ?? false)
        ? connectorDistance
        : 0.0;
    // A clean route stores no motion evidence; only diagnostics read it.
    final clean = track.recordingDetail == RouteRecordingDetail.clean;
    String? motionEvidenceId;
    if (!clean && sample.capturedMotionEvidence != null) {
      // Old evidence goes with every new one, and the fixes it belongs to
      // have to be there for it.
      await _send();
      motionEvidenceId = await _repository._persistMotionEvidence(
        _transaction,
        trackId: trackId,
        configurationEpochId: epoch.id,
        evidence: sample.capturedMotionEvidence,
        samplingProfile: sample.samplingProfile,
        now: now,
      );
    }
    final (pointRow, shared, readings) = await _rowsOf(
      request,
      epoch,
      segmentId: segmentId,
      sequence: sequence,
      motionEvidenceId: motionEvidenceId,
      now: storedAt,
    );
    final id = pointRow['id']! as String;
    _writes.insert('track_points', pointRow);
    if (readings != null) {
      _writes.insert('track_point_readings', <String, Object?>{
        'track_id': trackId,
        'sequence': sequence,
        'readings_json': readings,
      });
    }
    route.change(<String, Object?>{
      if (request.accepted) ...<String, Object?>{
        'start_lat': route.row['start_lat'] ?? sample.latitude,
        'start_lon': route.row['start_lon'] ?? sample.longitude,
        'end_lat': sample.latitude,
        'end_lon': sample.longitude,
        'total_distance_m': track.totalDistanceMeters + distanceDelta,
        'accepted_point_count': track.acceptedPointCount + 1,
      } else
        'rejected_point_count': track.rejectedPointCount + 1,
      'next_sequence': sequence + 1,
      'last_point_at': _timestamp(sample.capturedAt),
      'updated_at': storedAt,
    });
    (route.growth ??= _Growth()).add(
      (id: id, segmentId: segmentId, sequence: sequence),
      accepted: request.accepted,
      distance: distanceDelta,
      storedAt: storedAt,
    );

    // A clean route keeps only the gaps that mark a segment boundary, which
    // route geometry and exports join segments by, and none is visible.
    final gap = continuity != null &&
            previousAccepted != null &&
            (!clean || beforeSegmentId != segmentId)
        ? await _storeGap(
            request,
            continuity,
            epoch: epoch,
            afterPointId: id,
            segments: (beforeSegmentId, segmentId),
            previousRaw: previousRaw,
            previousAccepted: previousAccepted,
            connectorDistance: connectorDistance,
            visibleGaps: !clean,
            now: now,
          )
        : null;

    // The row as inserted; TrackPoint.fromDatabase reads only inserted
    // columns, so it needs no read back (append_point_row_test pins the
    // equality).
    final point = CaptureContexts.pointOf(pointRow, shared, readings);
    final added = route.added ??= AddedPoints();
    // Before the quality run: poor fixes at the stop this change records
    // are stop evidence.
    TrackStop? committedStop;
    if (stop is TrackStopExtend && !returnsStops) {
      (route.growth ??= _Growth()).stayedAtStop(point, now);
    } else if (stop != null) {
      await _send();
      committedStop = await _repository._applyStopChange(
        _transaction,
        point: point,
        change: stop,
        now: now,
        withoutRuns: clean,
      );
    }
    if (stop != null) added.changesStops = true;

    // A rejected run needs a raw point after the previous accepted one;
    // without one the scan would find nothing. A clean route stores no
    // quality runs.
    if (!clean &&
        request.accepted &&
        previousAccepted != null &&
        previousRaw != null &&
        previousRaw.sequence > previousAccepted.sequence) {
      await _send();
      await _repository._persistQualityRun(
        _transaction,
        trackId: trackId,
        beforePoint: previousAccepted,
        afterPointId: id,
        afterSequence: sequence,
        maximumAcceptedAccuracyMeters: config.maximumAcceptedAccuracyMeters,
        policyVersion:
            request.qualityPolicyVersion ?? epoch.qualityPolicyVersion,
        now: now,
      );
    }

    if (stepCount != null) {
      final (stored, previous) = steps!;
      final change = StepCountChange.of(
        stored: stored,
        previousCount: previous,
        trackId: trackId,
        segmentId: segmentId,
        generation: stepGeneration,
        stepCount: stepCount,
        coverage: sample.stepCoverage,
        now: now,
      );
      final collected = (route.growth ??= _Growth()).steps;
      collected[stepGeneration] = change.after(collected[stepGeneration]);
      route.generations[stepGeneration] = (change.row, change.count);
      if (change.changesTotals) added.steps = (stepGeneration, change.count);
      if (_repository._recordsDiagnosticHealthEvents) {
        await SqliteTrackRepository._recordStepCoverageChange(
          _transaction,
          trackId: trackId,
          before: change.coverageBefore,
          coverage: sample.stepCoverage,
          after: change.coverageAfter,
          at: sample.capturedAt,
        );
      }
    }
    added.add(
      accepted: request.accepted,
      capturedAt: sample.capturedAt,
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
      maximumPlausibleSpeedMetersPerSecond:
          config.maximumPlausibleSpeedMetersPerSecond,
      now: now,
    );
    final newest = readings == null
        ? point
        : CaptureContexts.pointOf(pointRow, shared, null);
    route.newest = newest;
    if (request.accepted) {
      route
        ..newestAccepted = newest
        ..newestInSegment.clear();
    }
    _fixesInBatch += 1;
    if (_fixesInBatch >= _mostFixes) await _send();
    return PointAppendResult(
      point: point,
      segmentId: segmentId,
      duplicate: false,
      gap: gap,
      stop: committedStop,
    );
  }

  /// Ends the segment and starts a new one with the fix captured at [at].
  /// Returns its ID.
  String _split(
    _RouteInMemory route,
    TrackingContinuityDecision continuity, {
    required DateTime at,
    required TrackPoint? previousRaw,
    required TrackPoint previousAccepted,
    required String now,
  }) {
    // The fixes so far belong to the old segment.
    _writeGrowth();
    final segmentId = _repository._idGenerator();
    final segmentNumber = route.track.segmentCount + 1;
    // The old segment ends at its newest fix: the phone recorded nothing
    // since. After its clock was set back, that is the accepted one.
    var recordedUntil = previousAccepted.capturedAt;
    if (previousRaw != null && previousRaw.capturedAt.isAfter(recordedUntil)) {
      recordedUntil = previousRaw.capturedAt;
    }
    final reason = 'continuity_${continuity.cause.name}';
    _writes
      ..update(
        'track_segments',
        <String, Object?>{
          'status': TrackSegmentStatus.interrupted.name,
          'ended_at': _timestamp(recordedUntil),
          'pause_reason': reason,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: <Object?>[route.track.currentSegmentId],
      )
      ..insert('track_segments', <String, Object?>{
        'id': segmentId,
        'track_id': route.id,
        'segment_number': segmentNumber,
        'status': TrackSegmentStatus.active.name,
        'started_at': _timestamp(at),
        'resumed_from_point_id': previousAccepted.id,
        'pause_reason': reason,
        'created_at': now,
        'updated_at': now,
      })
      ..update(
        'tracks',
        <String, Object?>{
          'current_segment_id': segmentId,
          'segment_count': segmentNumber,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: <Object?>[route.id],
      );
    route.change(<String, Object?>{
      'current_segment_id': segmentId,
      'segment_count': segmentNumber,
    });
    return segmentId;
  }

  /// The row of a fix, the values it shares with others of its capture
  /// context, and its activity readings.
  Future<(Map<String, Object?>, Map<String, Object?>, String?)> _rowsOf(
    PointWriteRequest request,
    TrackingConfigurationEpoch epoch, {
    required String segmentId,
    required int sequence,
    required String? motionEvidenceId,
    required String now,
  }) async {
    final sample = request.sample;
    final evidence = sample.capturedMotionEvidence;
    final activity = request.activity.evaluatedAt(
      sample.capturedAt,
      epoch.resolvedConfig.activityFreshnessThreshold,
    );
    String? time(DateTime? value) => value == null ? null : _timestamp(value);
    final id = _repository._idGenerator();
    // What repeats from fix to fix is stored once per capture context.
    final shared = <String, Object?>{
      'configuration_epoch_id': epoch.id,
      'monotonic_domain_id': sample.monotonicDomainId,
      'capture_generation_id': sample.captureGenerationId,
      'native_session_started_at': time(sample.nativeSessionStartedAt),
      'native_lifecycle': sample.nativeLifecycle?.name,
      'sampling_profile': sample.samplingProfile?.name,
      'quality_policy_version':
          request.qualityPolicyVersion ?? epoch.qualityPolicyVersion,
      'provider': sample.provider,
      'mock_evidence': sample.mockEvidence,
      'native_foreground_state': evidence?.nativeForegroundState,
      'activity_source': activity.source,
      'produced_by_accessory':
          SqliteTrackRepository._sqliteBool(sample.isProducedByAccessory),
    };
    final row = <String, Object?>{
      'id': id,
      'track_id': request.trackId,
      'segment_id': segmentId,
      'sequence': sequence,
      'latitude': sample.latitude,
      'longitude': sample.longitude,
      'altitude': sample.altitude,
      'horizontal_accuracy': sample.horizontalAccuracy,
      'vertical_accuracy': sample.verticalAccuracy,
      'speed': sample.speed,
      'speed_accuracy': sample.speedAccuracy,
      'heading': sample.heading,
      'heading_accuracy': sample.headingAccuracy,
      'captured_at': _timestamp(sample.capturedAt),
      'persisted_at': now,
      'activity_type': activity.type.value,
      'activity_confidence': activity.confidence,
      'activity_raw_type': activity.rawType,
      'activity_evidence_state': activity.evidenceState.name,
      'activity_age_ms': activity.age?.inMilliseconds,
      'activity_probabilities_json': jsonEncode(<String, int>{
        for (final entry in activity.probabilities.entries)
          entry.key.value: entry.value,
      }),
      'screen_interactive':
          SqliteTrackRepository._sqliteBool(evidence?.screenInteractive),
      'battery_saver_active':
          SqliteTrackRepository._sqliteBool(evidence?.batterySaverActive),
      'motion_evidence_id': motionEvidenceId,
      'motion_state': request.motionState.name,
      'is_mocked': sample.isMocked ? 1 : 0,
      'mock_detection_available': sample.mockDetectionAvailable ? 1 : 0,
      'mock_assessment': sample.mockAssessment.name,
      'native_event_id': sample.eventId,
      'context_id': await contexts.idFor(_transaction, request.trackId, shared),
      'native_received_at': time(sample.nativeReceivedAt),
      'provider_time_delta_ms_at_receipt': sample.providerTimeDeltaMsAtReceipt,
      'monotonic_fix_nanos': sample.monotonicFixNanos,
      'monotonic_received_nanos': sample.monotonicReceivedNanos,
      'step_count': sample.stepCount,
      'activity_recorded_at': time(request.activity.recordedAt),
      'accepted': request.accepted ? 1 : 0,
      'quality_flags': request.qualityFlags,
      'rejection_reason': request.rejectionReason,
    };
    final readings = sample.activityReadings.isEmpty
        ? null
        : jsonEncode(<Map<String, Object?>>[
            for (final reading in sample.activityReadings)
              reading.toStoredMap(),
          ]);
    return (row, shared, readings);
  }

  Future<TrackingContinuityGap?> _storeGap(
    PointWriteRequest request,
    TrackingContinuityDecision continuity, {
    required TrackingConfigurationEpoch epoch,
    required String afterPointId,
    required (String, String) segments,
    required TrackPoint? previousRaw,
    required TrackPoint previousAccepted,
    required double connectorDistance,
    required bool visibleGaps,
    required DateTime now,
  }) async {
    await _send();
    final sample = request.sample;
    final providerGap =
        sample.capturedAt.difference(previousAccepted.capturedAt);
    final rawReceiptGap = previousRaw?.nativeReceivedAt == null ||
            sample.nativeReceivedAt == null
        ? null
        : sample.nativeReceivedAt!.difference(previousRaw!.nativeReceivedAt!);
    final gapVisible = visibleGaps &&
        TrackingContinuityGap.visibleFor(
          cause: continuity.cause,
          providerGap: providerGap.isNegative ? null : providerGap,
          straightLineDistanceMeters: connectorDistance,
        );
    final inserted = await _transaction.insert(
      'track_continuity_gaps',
      <String, Object?>{
        'id': _repository._idGenerator(),
        'visible': gapVisible ? 1 : 0,
        'track_id': request.trackId,
        'before_point_id': previousAccepted.id,
        'after_point_id': afterPointId,
        'before_segment_id': segments.$1,
        'after_segment_id': segments.$2,
        'provider_gap_ms':
            providerGap.isNegative ? null : providerGap.inMilliseconds,
        'raw_receipt_gap_ms': rawReceiptGap == null || rawReceiptGap.isNegative
            ? null
            : rawReceiptGap.inMilliseconds,
        'straight_line_distance_m': connectorDistance,
        'cause': continuity.cause.name,
        'treatment': continuity.treatment.name,
        'distance_treatment': (continuity.excludeConnectorFromMeasuredDistance
                ? TrackingGapDistanceTreatment.excluded
                : TrackingGapDistanceTreatment.measured)
            .name,
        'native_capture_generation': sample.captureGenerationId,
        'configuration_epoch_id': epoch.id,
        'continuity_policy_version': continuity.policyVersion,
        'created_at': _timestamp(now),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    if (inserted != 0) {
      await RouteSummaryStore.onGap(
        _transaction,
        request.trackId,
        visible: gapVisible,
        now: now,
      );
    }
    final rows = await _transaction.query(
      'track_continuity_gaps',
      where: 'track_id = ? AND after_point_id = ? '
          'AND continuity_policy_version = ? AND review_run_id IS NULL',
      whereArgs: <Object?>[
        request.trackId,
        afterPointId,
        continuity.policyVersion,
      ],
      limit: 1,
    );
    return rows.isEmpty
        ? null
        : TrackingContinuityGap.fromDatabase(rows.single);
  }
}

/// What the next fix of a route needs, as the statements collected so far
/// leave it.
final class _RouteInMemory {
  _RouteInMemory(Map<String, Object?> row, {this.isActiveOne = false})
      : row = Map<String, Object?>.of(row);

  /// Whether it was found as the route that records.
  final bool isActiveOne;

  final Map<String, Object?> row;
  String get id => row['id']! as String;

  Track? _track;
  Track get track => _track ??= Track.fromDatabase(row);

  void change(Map<String, Object?> values) {
    row.addAll(values);
    _track = null;
  }

  bool knowsNewest = false;
  TrackPoint? newest;
  TrackPoint? newestAccepted;

  /// For a segment without the newest accepted fix.
  final Map<String, TrackPoint?> newestInSegment = <String, TrackPoint?>{};

  /// Newest first.
  List<Map<String, Object?>>? epochs;

  /// The summary row as it was before the transaction, when it is known.
  Map<String, Object?>? summary;

  final Map<String, (Map<String, Object?>?, int?)> generations =
      <String, (Map<String, Object?>?, int?)>{};

  /// What the summary doesn't contain yet.
  AddedPoints? added;

  /// What the rows of the route, its segment, Trip and stop don't contain yet.
  _Growth? growth;
}

typedef _StoredFix = ({String id, String segmentId, int sequence});

/// What fixes of one segment change in the rows above them.
final class _Growth {
  /// The columns of a route that a fix changes; [_RouteInMemory.row] has them.
  static const trackColumns = <String>[
    'next_sequence',
    'start_lat',
    'start_lon',
    'end_lat',
    'end_lon',
    'total_distance_m',
    'accepted_point_count',
    'rejected_point_count',
    'last_point_at',
    'updated_at',
  ];

  var accepted = 0;
  var rejected = 0;

  /// The first and the newest fix the route keeps.
  _StoredFix? first;
  _StoredFix? last;
  String? acceptedAt;

  /// The distances to add, without those that add nothing.
  final distances = <double>[];

  /// Fixes at the open stop, the newest of them and when it was stored.
  var atStop = 0;
  TrackPoint? newestAtStop;
  DateTime? atStopStoredAt;

  /// Per capture generation.
  final steps = <String, StepCountChange>{};

  void add(
    _StoredFix fix, {
    required bool accepted,
    required double distance,
    required String storedAt,
  }) {
    if (!accepted) {
      rejected += 1;
      return;
    }
    this.accepted += 1;
    first ??= fix;
    last = fix;
    acceptedAt = storedAt;
    if (distance != 0) distances.add(distance);
  }

  void stayedAtStop(TrackPoint point, DateTime storedAt) {
    atStop += 1;
    newestAtStop = point;
    atStopStoredAt = storedAt;
  }
}

/// Transaction-bound reads and appends for one batch of fixes, from
/// [SqliteTrackRepository.ingestBatch]. Valid only inside the batch.
final class PointIngestSession {
  PointIngestSession._(this._repository, this._transaction, this._appender);

  final SqliteTrackRepository _repository;
  final Transaction _transaction;
  final _PointAppender _appender;
  var _isOpen = true;

  _PointAppender get _fixes {
    if (!_isOpen) throw StateError('The ingest batch has ended.');
    return _appender;
  }

  Future<Track?> findActiveTrack() => _fixes.findActiveTrack();

  Future<TrackPoint?> findLastRawPoint(String trackId) =>
      _fixes.findLastRawPoint(trackId);

  Future<TrackPoint?> findLastAcceptedPoint(
    String trackId, {
    String? segmentId,
  }) =>
      _fixes.findLastAcceptedPoint(trackId, segmentId: segmentId);

  Future<TrackingConfigurationEpoch?> activeConfigurationEpoch(
    String trackId,
  ) =>
      _fixes.activeConfigurationEpoch(trackId);

  Future<DecisionTail?> decisionTail(
    String trackId, {
    required String segmentId,
    required Duration lookBack,
  }) async {
    await _fixes._send();
    return SqliteTrackRepository._decisionTailIn(
      _transaction,
      trackId,
      _appender.contexts,
      segmentId: segmentId,
      lookBack: lookBack,
    );
  }

  Future<TrackStop?> findOpenTrackStop(String trackId) async {
    await _fixes._send();
    return _repository._findOpenTrackStopIn(_transaction, trackId);
  }

  Future<PointAppendResult> append(
    PointWriteRequest request,
    TrackingContinuityDecision? continuity,
    TrackStopChange? stop,
  ) =>
      _fixes.append(request, continuity, stop);
}
