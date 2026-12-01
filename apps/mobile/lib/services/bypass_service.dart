import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_client.dart';

typedef JsonMap = Map<String, dynamic>;
typedef StringMap = Map<String, String>;

class BypassService {
  final Dio dio;

  static const String _apiHost = 'https://api.sspillowy.com';
  static const String _cacheKey = 'cached_security_bypasses';

  String? lastDecisionError;

  BypassService(Dio dioClient) : dio = dioClient;

  String _resolveUrl(String apiV1Path) {
    final base = dio.options.baseUrl;
    if (base.endsWith('/api/v1')) {
      return '$base$apiV1Path';
    }
    return '$_apiHost/api/v1$apiV1Path';
  }

  Future<StringMap> _buildAuthHeaders({
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final effectiveToken = token ?? await ApiClient.readStoredToken();
    final effectiveSession = sessionId ?? effectiveToken;
    final effectiveWorkspace =
        workspaceId ?? prefs.getString('selected_workspace_id');

    return {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (effectiveToken != null && effectiveToken.isNotEmpty)
        'Authorization': 'Bearer $effectiveToken',
      if (effectiveSession != null && effectiveSession.isNotEmpty)
        'X-Session-Id': effectiveSession,
      if (effectiveWorkspace != null && effectiveWorkspace.isNotEmpty)
        'X-Workspace-Id': effectiveWorkspace,
    };
  }

  List<dynamic> _extractList(dynamic data) {
    if (data is List) return data;
    if (data is Map) {
      final mapData = JsonMap.from(data);
      for (final key in ['bypasses', 'items', 'data', 'results', 'findings']) {
        if (mapData[key] is List) {
          return mapData[key] as List<dynamic>;
        }
      }
    }
    return [];
  }

  Future<List<dynamic>> getBypasses({
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final headers = await _buildAuthHeaders(
      token: token,
      workspaceId: workspaceId,
      sessionId: sessionId,
    );

    try {
      final response = await dio.get(
        _resolveUrl('/security-gates/bypasses'),
        options: Options(headers: headers),
      );

      final resultList = List<dynamic>.from(_extractList(response.data));

      // Sincronizar también hallazgos marcados como ACCEPTED_RISK / EXEMPTED
      // si no figuran aún en la lista del Security Gate
      try {
        final findingsRes = await dio.get(
          _resolveUrl('/findings'),
          options: Options(headers: headers),
        );
        final findingsList = _extractList(findingsRes.data);
        final existingIds = resultList
            .whereType()
            .map((e) => (e['finding_id'] ?? e['id'] ?? '').toString())
            .toSet();

        for (final item in findingsList) {
          if (item is Map) {
            final status = (item['status'] ?? '').toString().toUpperCase();
            final fId = (item['id'] ?? '').toString();
            if ((status == 'ACCEPTED_RISK' || status == 'EXEMPTED') &&
                fId.isNotEmpty &&
                !existingIds.contains(fId)) {
              resultList.add({
                'id': 'finding_$fId',
                'finding_id': fId,
                'rule': item['title'] ??
                    item['rule_id'] ??
                    item['cwe'] ??
                    'Excepción de Hallazgo',
                'title': item['title'] ?? 'Excepción aprobada',
                'status': 'APPROVED',
                'severity': item['severity'] ?? 'HIGH',
                'repository_name': item['repository_name'] ??
                    item['repo'] ??
                    item['repository'] ??
                    'Repositorio vinculado',
                'reason': item['note'] ??
                    item['summary'] ??
                    'Excepción aprobada desde plataforma',
                'requested_by':
                    item['updated_by'] ?? item['user_email'] ?? 'Guardia HITL',
                'created_at': item['updated_at'] ??
                    item['created_at'] ??
                    DateTime.now().toIso8601String(),
              });
            }
          }
        }
      } catch (_) {}

      await prefs.setString(_cacheKey, jsonEncode(resultList));
      return resultList;
    } catch (e) {
      debugPrint('Error en getBypasses (Backend): $e. Cargando caché local...');

      final cachedString = prefs.getString(_cacheKey);
      if (cachedString != null) {
        try {
          final List<dynamic> cachedList = jsonDecode(cachedString);
          return cachedList;
        } catch (jsonErr) {
          debugPrint('Error decodificando caché de bypasses: $jsonErr');
        }
      }
      return [];
    }
  }

  Future<JsonMap?> getBypassById(
    String id, {
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    try {
      final list = await getBypasses(
        token: token,
        workspaceId: workspaceId,
        sessionId: sessionId,
      );
      for (final item in list) {
        if (item is Map && (item['id'] ?? '').toString() == id) {
          return JsonMap.from(item);
        }
      }
    } catch (_) {}

    return null;
  }

  Future<bool> decideBypass(
    String id,
    String action, {
    String? reason,
    String? expectedCommitSha,
    bool acknowledgeContextChange = false,
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    lastDecisionError = null;
    final headers = await _buildAuthHeaders(
      token: token,
      workspaceId: workspaceId,
      sessionId: sessionId,
    );

    final payload = <String, dynamic>{
      'note': reason ?? 'Procesado desde la app móvil',
      if (expectedCommitSha != null && expectedCommitSha.isNotEmpty)
        'expected_commit_sha': expectedCommitSha,
      if (acknowledgeContextChange) 'acknowledge_context_change': true,
    };

    try {
      final response = await dio.post(
        _resolveUrl('/security-gates/bypasses/$id/$action'),
        data: payload,
        options: Options(headers: headers),
      );
      return response.statusCode == 200 || response.statusCode == 201;
    } on DioException catch (e) {
      final detail = e.response?.data is Map
          ? (e.response?.data['detail']?.toString())
          : null;
      lastDecisionError = detail ??
          'Error al sincronizar con el servidor (${e.response?.statusCode ?? "red"}).';
      debugPrint('Error al $action el bypass $id: $lastDecisionError');
      return false;
    } catch (e) {
      lastDecisionError = 'Error inesperado al procesar la solicitud.';
      debugPrint('Error al $action el bypass $id: $e');
      return false;
    }
  }

  Future<bool> approveBypass(
    String id, {
    String? reason,
    String? expectedCommitSha,
    bool acknowledgeContextChange = false,
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    return decideBypass(
      id,
      'approve',
      reason: reason,
      expectedCommitSha: expectedCommitSha,
      acknowledgeContextChange: acknowledgeContextChange,
      token: token,
      workspaceId: workspaceId,
      sessionId: sessionId,
    );
  }

  Future<bool> rejectBypass(
    String id, {
    String? reason,
    String? token,
    String? workspaceId,
    String? sessionId,
  }) async {
    return decideBypass(
      id,
      'reject',
      reason: reason,
      token: token,
      workspaceId: workspaceId,
      sessionId: sessionId,
    );
  }
}
