/// Assembly project model matching backend `ProjectResponse`.
class Project {
  final String id;
  final String? userId;
  final String name;
  final String? description;
  final String? filePath;
  final double? fileSizeMb;
  final String? fileType;
  final String? status;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  Project({
    required this.id,
    this.userId,
    required this.name,
    this.description,
    this.filePath,
    this.fileSizeMb,
    this.fileType,
    this.status,
    this.createdAt,
    this.updatedAt,
  });

  factory Project.fromJson(Map<String, dynamic> json) {
    return Project(
      id: json['id']?.toString() ?? '',
      userId: json['user_id']?.toString(),
      name: json['name']?.toString() ?? '',
      description: json['description']?.toString(),
      filePath: json['file_path']?.toString(),
      fileSizeMb: (json['file_size_mb'] as num?)?.toDouble(),
      fileType: json['file_type']?.toString(),
      status: json['status']?.toString(),
      createdAt: json['created_at'] != null
          ? DateTime.tryParse(json['created_at'].toString())
          : null,
      updatedAt: json['updated_at'] != null
          ? DateTime.tryParse(json['updated_at'].toString())
          : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      if (userId != null) 'user_id': userId,
      'name': name,
      if (description != null) 'description': description,
      if (filePath != null) 'file_path': filePath,
      if (fileSizeMb != null) 'file_size_mb': fileSizeMb,
      if (fileType != null) 'file_type': fileType,
      if (status != null) 'status': status,
      if (createdAt != null) 'created_at': createdAt!.toIso8601String(),
      if (updatedAt != null) 'updated_at': updatedAt!.toIso8601String(),
    };
  }

  Project copyWith({
    String? name,
    String? description,
    String? filePath,
    double? fileSizeMb,
    String? fileType,
    String? status,
    DateTime? updatedAt,
  }) {
    return Project(
      id: id,
      userId: userId,
      name: name ?? this.name,
      description: description ?? this.description,
      filePath: filePath ?? this.filePath,
      fileSizeMb: fileSizeMb ?? this.fileSizeMb,
      fileType: fileType ?? this.fileType,
      status: status ?? this.status,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
