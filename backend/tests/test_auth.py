"""
Tests for authentication endpoints.
"""
import pytest
from fastapi import status


class TestAuthRegistration:
    """Tests for user registration endpoint."""

    def test_register_new_user(self, client, test_user_data):
        """Test successful user registration."""
        response = client.post("/api/v1/auth/register", json=test_user_data)

        assert response.status_code == status.HTTP_201_CREATED
        data = response.json()
        assert data["email"] == test_user_data["email"]
        assert data["full_name"] == test_user_data["full_name"]
        assert "id" in data
        assert "password" not in data
        assert "password_hash" not in data

    def test_register_duplicate_email(self, client, test_user_data):
        """Test registration with existing email fails."""
        # Register first user
        client.post("/api/v1/auth/register", json=test_user_data)

        # Try to register again with same email
        response = client.post("/api/v1/auth/register", json=test_user_data)

        assert response.status_code == status.HTTP_400_BAD_REQUEST
        assert "already registered" in response.json()["detail"].lower()

    def test_register_invalid_email(self, client):
        """Test registration with invalid email format fails."""
        invalid_data = {
            "email": "not-an-email",
            "password": "testpass123",
            "full_name": "Test User"
        }
        response = client.post("/api/v1/auth/register", json=invalid_data)

        assert response.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT

    def test_register_missing_fields(self, client):
        """Test registration with missing required fields fails."""
        incomplete_data = {
            "email": "test@example.com"
            # Missing password and full_name
        }
        response = client.post("/api/v1/auth/register", json=incomplete_data)

        assert response.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT


class TestAuthLogin:
    """Tests for user login endpoint."""

    def test_login_success(self, client, test_user, test_user_data):
        """Test successful login returns JWT tokens."""
        response = client.post(
            "/api/v1/auth/login",
            data={
                "username": test_user_data["email"],
                "password": test_user_data["password"]
            }
        )

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert "access_token" in data
        assert "refresh_token" in data
        assert data["token_type"] == "bearer"
        assert len(data["access_token"]) > 0

    def test_login_wrong_password(self, client, test_user, test_user_data):
        """Test login with wrong password fails."""
        response = client.post(
            "/api/v1/auth/login",
            data={
                "username": test_user_data["email"],
                "password": "wrongpassword"
            }
        )

        assert response.status_code == status.HTTP_401_UNAUTHORIZED
        assert "incorrect" in response.json()["detail"].lower()

    def test_login_nonexistent_user(self, client):
        """Test login with non-existent email fails."""
        response = client.post(
            "/api/v1/auth/login",
            data={
                "username": "nonexistent@example.com",
                "password": "somepassword"
            }
        )

        assert response.status_code == status.HTTP_401_UNAUTHORIZED

    def test_login_missing_credentials(self, client):
        """Test login without credentials fails."""
        response = client.post("/api/v1/auth/login", data={})

        assert response.status_code == status.HTTP_422_UNPROCESSABLE_CONTENT


class TestAuthTokenRefresh:
    """Tests for token refresh endpoint."""

    def test_refresh_token_success(self, client, test_user, test_user_data):
        """Test token refresh with valid refresh token."""
        # First login to get tokens
        login_response = client.post(
            "/api/v1/auth/login",
            data={
                "username": test_user_data["email"],
                "password": test_user_data["password"]
            }
        )
        refresh_token = login_response.json()["refresh_token"]

        # Try to refresh token
        response = client.post(
            "/api/v1/auth/refresh",
            json={"refresh_token": refresh_token}
        )

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert "access_token" in data
        assert "refresh_token" in data
        assert data["token_type"] == "bearer"

    def test_refresh_token_invalid(self, client):
        """Test token refresh with invalid token fails."""
        response = client.post(
            "/api/v1/auth/refresh",
            json={"refresh_token": "invalid_token_here"}
        )

        assert response.status_code == status.HTTP_401_UNAUTHORIZED


class TestAuthProtectedEndpoints:
    """Tests for authentication on protected endpoints."""

    def test_access_protected_without_token(self, client):
        """Test accessing protected endpoint without token fails."""
        response = client.get("/api/v1/auth/me")

        assert response.status_code == status.HTTP_401_UNAUTHORIZED

    def test_access_protected_with_invalid_token(self, client):
        """Test accessing protected endpoint with invalid token fails."""
        headers = {"Authorization": "Bearer invalid_token"}
        response = client.get("/api/v1/auth/me", headers=headers)

        assert response.status_code == status.HTTP_401_UNAUTHORIZED

    def test_access_protected_with_valid_token(self, client, auth_headers, test_user):
        """Test accessing protected endpoint with valid token succeeds."""
        response = client.get("/api/v1/auth/me", headers=auth_headers)

        assert response.status_code == status.HTTP_200_OK
        data = response.json()
        assert data["email"] == test_user["email"]
        assert data["id"] == test_user["id"]


class TestAuthSecurityHardening:
    """Tests for JWT type enforcement, inactive refresh, password change, and startup guard."""

    def test_refresh_token_rejected_as_access_token(self, client, test_user, test_user_data):
        login_resp = client.post(
            "/api/v1/auth/login",
            data={"username": test_user_data["email"], "password": test_user_data["password"]},
        )
        refresh_tok = login_resp.json()["refresh_token"]

        resp = client.get("/api/v1/auth/me", headers={"Authorization": f"Bearer {refresh_tok}"})
        assert resp.status_code == status.HTTP_401_UNAUTHORIZED

    def test_access_token_rejected_on_refresh_endpoint(self, client, test_user, test_user_data):
        login_resp = client.post(
            "/api/v1/auth/login",
            data={"username": test_user_data["email"], "password": test_user_data["password"]},
        )
        access_tok = login_resp.json()["access_token"]

        resp = client.post("/api/v1/auth/refresh", json={"refresh_token": access_tok})
        assert resp.status_code == status.HTTP_401_UNAUTHORIZED

    def test_refresh_rejected_for_inactive_user(self, client, db, test_user, test_user_data):
        from app.models.user import User

        login_resp = client.post(
            "/api/v1/auth/login",
            data={"username": test_user_data["email"], "password": test_user_data["password"]},
        )
        refresh_tok = login_resp.json()["refresh_token"]

        user = db.query(User).filter(User.email == test_user_data["email"]).first()
        user.is_active = False
        db.commit()

        resp = client.post("/api/v1/auth/refresh", json={"refresh_token": refresh_tok})
        assert resp.status_code == status.HTTP_400_BAD_REQUEST

    def test_malformed_uuid_sub_returns_401(self, client):
        from app.services.auth import create_access_token

        bad_token = create_access_token(data={"sub": "not-a-uuid"})
        resp = client.get("/api/v1/auth/me", headers={"Authorization": f"Bearer {bad_token}"})
        assert resp.status_code == status.HTTP_401_UNAUTHORIZED

    def test_login_json_success(self, client, test_user, test_user_data):
        resp = client.post(
            "/api/v1/auth/login/json",
            json={"email": test_user_data["email"], "password": test_user_data["password"]},
        )
        assert resp.status_code == status.HTTP_200_OK
        assert "access_token" in resp.json()

    def test_change_password_success_and_wrong_password(self, client, auth_headers, test_user_data):
        # Wrong current password -> 400
        bad = client.post(
            "/api/v1/auth/change-password",
            json={"current_password": "wrongpassword", "new_password": "NewSecurePassword123"},
            headers=auth_headers,
        )
        assert bad.status_code == status.HTTP_400_BAD_REQUEST

        # Correct current password -> 200
        ok = client.post(
            "/api/v1/auth/change-password",
            json={"current_password": test_user_data["password"], "new_password": "NewSecurePassword123"},
            headers=auth_headers,
        )
        assert ok.status_code == status.HTTP_200_OK

        # Old password no longer logs in; new password works
        old_login = client.post(
            "/api/v1/auth/login",
            data={"username": test_user_data["email"], "password": test_user_data["password"]},
        )
        assert old_login.status_code == status.HTTP_401_UNAUTHORIZED

        new_login = client.post(
            "/api/v1/auth/login",
            data={"username": test_user_data["email"], "password": "NewSecurePassword123"},
        )
        assert new_login.status_code == status.HTTP_200_OK

    def test_default_secret_key_blocked_in_production(self, monkeypatch):
        from app.main import _validate_security_settings
        from app.config import settings

        monkeypatch.delenv("TESTING", raising=False)
        monkeypatch.setattr(settings, "DEBUG", False)
        monkeypatch.setattr(settings, "SECRET_KEY", "dev-secret-key-change-in-production")

        with pytest.raises(RuntimeError, match="SECRET_KEY"):
            _validate_security_settings()
