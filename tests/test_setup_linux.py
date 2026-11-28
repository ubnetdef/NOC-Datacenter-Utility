import json
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import deploy.setup_wizard as setup_wizard
from deploy.setup_wizard import (
    SetupError, apache_config, collect_profiles, ensure_dashboard_configs, pam_config,
    validate_bind_address, validate_proxy_ip, write_atomic,
)


class SetupWizardTests(unittest.TestCase):
    def test_auth_form_dependency_is_enabled(self):
        self.assertIn("request", setup_wizard.REQUIRED_APACHE_MODULES)

    def test_proxy_address_and_generated_virtual_hosts_are_restricted(self):
        self.assertEqual(validate_proxy_ip("192.0.2.10"), "192.0.2.10")
        self.assertEqual(validate_proxy_ip("127.0.0.1"), "127.0.0.1")
        config = apache_config("192.0.2.10", "192.0.2.20")
        self.assertIn("AuthPAMService noc-management", config)
        self.assertIn("AuthFormProvider PAM", config)
        self.assertIn("AuthFormLoginRequiredLocation /login", config)
        for asset in ("style.css", "login.js"):
            self.assertIn(
                f"<Location /{asset}>\n"
                "        AuthType None\n"
                "        <RequireAll>\n"
                "            Require ip 192.0.2.10\n"
                "        </RequireAll>\n"
                "    </Location>",
                config,
            )
        self.assertIn("SetHandler form-login-handler", config)
        self.assertIn("SetHandler form-logout-handler", config)
        self.assertIn("SessionCookieRemove On", config)
        self.assertIn("SessionCryptoPassphraseFile /etc/apache2/noc-session-key", config)
        self.assertIn("__Host-noc-management path=/;HttpOnly;Secure;SameSite=Strict", config)
        self.assertGreaterEqual(config.count("Require ip 192.0.2.10"), 4)
        self.assertIn("Listen 192.0.2.20:8081", config)
        self.assertIn("ProxyPass / http://127.0.0.1:8082/", config)
        self.assertNotIn("SSLCertificateFile", config)
        self.assertIn("RequestHeader unset Authorization", config)
        self.assertNotIn("AuthType Basic", config)
        self.assertIn("pam_succeed_if.so user ingroup noc-admin", pam_config())

    @patch("deploy.setup_wizard.local_interface_addresses", return_value=["192.0.2.20", "10.1.2.3"])
    def test_bind_address_must_be_assigned_to_the_host_or_loopback(self, interfaces):
        self.assertEqual(validate_bind_address("192.0.2.20"), "192.0.2.20")
        self.assertEqual(validate_bind_address("127.0.0.1"), "127.0.0.1")
        with self.assertRaises(SetupError):
            validate_bind_address("192.0.2.99")
        with self.assertRaises(SetupError):
            validate_bind_address("::1")

    @patch("deploy.setup_wizard.confirm", return_value=False)
    @patch("deploy.setup_wizard.getpass.getpass", return_value="readonly-password")
    @patch("deploy.setup_wizard.prompt", side_effect=["server-bmc", "1", "reader", ""])
    def test_profile_wizard_stores_redfish_password_in_secret_json(self, prompt, getpass, confirm):
        profile_document = collect_profiles()
        self.assertEqual(
            json.loads(profile_document),
            {"profiles": {"server-bmc": {
                "protocol": "redfish",
                "username": "reader",
                "password": "readonly-password",
            }}},
        )

    @patch("deploy.setup_wizard.getpass.getpass", return_value="community\nwith-newline")
    @patch("deploy.setup_wizard.prompt", side_effect=["switch-snmp", "2"])
    def test_profile_wizard_rejects_unusable_snmp_community(self, prompt, getpass):
        with self.assertRaises(SetupError):
            collect_profiles()

    def test_dashboard_config_ownership_tracks_only_files_created_by_setup(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            configuration = root / "Configuration"
            configuration.mkdir()
            template = configuration / "dashboard.example.json"
            template.write_text('{"services":[],"devices":[]}\n', encoding="utf-8")
            existing_config = configuration / "management.json"
            existing_config.write_text('{"services":[],"devices":[]}\n', encoding="utf-8")
            state = {"created_dashboard_config_hashes": {}}
            with (
                patch.object(setup_wizard, "ROOT", root),
                patch.object(setup_wizard, "INSTALL_STATE", state),
                patch.object(setup_wizard, "save_installer_state"),
                patch.object(setup_wizard.os, "chown", create=True),
            ):
                ensure_dashboard_configs()

            created_config = configuration / "status.json"
            self.assertEqual(
                state["created_dashboard_config_hashes"],
                {"status.json": hashlib.sha256(created_config.read_bytes()).hexdigest()},
            )
            self.assertTrue(existing_config.exists())

    def test_setup_retry_does_not_backup_its_own_configuration(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            secrets = root / "secrets"
            secrets.mkdir()
            apache_site = root / "apache" / "noc.conf"
            pam_service = root / "pam" / "noc-management"
            apache_site.parent.mkdir()
            pam_service.parent.mkdir()
            paths = (
                (apache_site, "apache_site_preexisting", "apache_site_backup"),
                (pam_service, "pam_service_preexisting", "pam_service_backup"),
                (secrets / "deployment.env", "deployment_env_preexisting", "deployment_env_backup"),
            )
            state = {
                preexisting_key: False
                for _, preexisting_key, _ in paths
            }
            state.update({backup_key: None for _, _, backup_key in paths})
            with (
                patch.object(setup_wizard, "APACHE_SITE", apache_site),
                patch.object(setup_wizard, "PAM_SERVICE", pam_service),
                patch.object(setup_wizard, "SECRETS_DIR", secrets),
                patch.object(setup_wizard, "INSTALL_STATE", state),
                patch.object(setup_wizard, "save_installer_state"),
            ):
                for path, _, _ in paths:
                    path.write_text("first setup attempt\n", encoding="utf-8")
                    write_atomic(path, "setup retry\n", 0o600)

            for path, _, _ in paths:
                self.assertEqual(path.read_text(encoding="utf-8"), "setup retry\n")
                self.assertEqual(list(path.parent.glob(path.name + ".backup-*")), [])


if __name__ == "__main__":
    unittest.main()
