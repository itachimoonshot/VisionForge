/// User model matching backend `UserResponse`.
class User {
  final String id;
  final String email;
  final String? fullName;
  final bool isActive;
  final int storageQuotaMb;
  final DateTime createdAt;

  User({
    required this.id,
    required this.email,
    this.fullName,
    required this.isActive,
    required this.storageQuotaMb,
    required this.createdAt,
  });

  factory User.fromJson(Map<String, dynamic> json) {
    return User(
      id: json['id']?.toString() ?? '',
      email: json['email']?.toString() ?? '',
      fullName: json['full_name']?.toString(),
      isActive: json['is_active'] as bool? ?? true,
      storageQuotaMb: (json['storage_quota_mb'] as num?)?.toInt() ?? 0,
      createdAt: json['created_at'] != null
          ? DateTime.tryParse(json['created_at'].toString()) ?? DateTime.now()
          : DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'email': email,
      'full_name': fullName,
      'is_active': isActive,
      'storage_quota_mb': storageQuotaMb,
      'created_at': createdAt.toIso8601String(),
    };
  }
}
