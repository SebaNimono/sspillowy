import 'package:dio/dio.dart';
import '../services/api_client.dart';
import '../services/bypass_service.dart';

class IncidentRepository {
  final ApiClient _apiClient;
  late final BypassService _bypassService;

  IncidentRepository(this._apiClient) {
    _bypassService = BypassService(_apiClient.dio);
  }

  /// Obtiene la lista de hallazgos pendientes (Bandeja)
  Future<List<dynamic>> getPendingIncidents({
    String? status,
    String? severity,
    String? query,
  }) async {
    try {
      final queryParams = <String, dynamic>{};
      if (status != null) queryParams['status'] = status;
      if (severity != null) queryParams['severity'] = severity;
      if (query != null && query.isNotEmpty) queryParams['q'] = query;

      final response = await _apiClient.dio.get(
        '/findings',
        queryParameters: queryParams,
      );

      final data = response.data;
      if (data is List) return data;
      if (data is Map) {
        final rawList = data['findings'] ?? data['data'] ?? data['items'] ?? [];
        return rawList is List ? rawList : [];
      }
      return [];
    } on DioException catch (e) {
      throw Exception(
          e.response?.data['detail'] ?? 'Error al obtener hallazgos');
    }
  }

  /// Obtiene la lista de Bypasses y Excepciones registradas (Gobernanza)
  Future<List<dynamic>> getBypasses() async {
    return await _bypassService.getBypasses();
  }

  /// Solicita / Aprueba una Excepción (Bypass) con sincronización al servidor
  Future<bool> approveException({
    required String incidentId,
    required int durationHours,
    required String justification,
  }) async {
    try {
      final response = await _apiClient.dio.patch(
        '/findings/$incidentId',
        data: {
          'status': 'ACCEPTED_RISK',
          'note': '[$durationHours h] $justification',
        },
      );
      return response.statusCode == 200 || response.statusCode == 201;
    } on DioException catch (e) {
      throw Exception(
          e.response?.data['detail'] ?? 'Error al registrar excepción');
    }
  }

  /// Confirma un Bloqueo de Despliegue
  Future<bool> confirmBlock({
    required String incidentId,
    required String reason,
  }) async {
    try {
      final response = await _apiClient.dio.patch(
        '/findings/$incidentId',
        data: {
          'status': 'IN_REVIEW',
          'note': 'BLOQUEADO: $reason',
        },
      );
      return response.statusCode == 200 || response.statusCode == 201;
    } on DioException catch (e) {
      throw Exception(
          e.response?.data['detail'] ?? 'Error al confirmar bloqueo');
    }
  }
}
