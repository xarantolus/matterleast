// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'read_report.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

ReadReport _$ReadReportFromJson(Map<String, dynamic> json) => ReadReport(
  upTo: (json['upTo'] as num).toInt(),
  viewedBefore: (json['viewedBefore'] as num).toInt(),
  teamId: json['teamId'] as String? ?? '',
);

Map<String, dynamic> _$ReadReportToJson(ReadReport instance) =>
    <String, dynamic>{
      'upTo': instance.upTo,
      'viewedBefore': instance.viewedBefore,
      'teamId': instance.teamId,
    };
