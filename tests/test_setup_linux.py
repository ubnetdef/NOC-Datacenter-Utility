import json
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import deploy.setup_wizard as setup_wizard
from deploy.setup_wizard import (
    SetupError, apache_config, collect_profiles, ensure_dashboard_configs, pam_config,
    validate_bind_address, validate_proxy_ip,
)


class SetupWizardTests(unittest.TestCase):
    def test_proxy_address_and_generated_virtual_hosts_are_restricted(self):
        self.assertEqual(validate_proxy_ip("192.0.2.10"), "192.0.2.10")
        self.assertEqual(validate_proxy_ip("127.0.0.1"), "127.0.0.1")
        config = apache_config("192.0.2.10", "192.0.2.20")
        self.assertIn("AuthPAMService noc-management", config)
        self.assertIn("AuthFormProvider PAM", config)
        self.assertIn("AuthFormLoginRequiredLocation /login", config)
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


if __name__ == "__main__":
    unittest.main()
