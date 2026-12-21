import pathlib, plistlib, subprocess, unittest, json
root = pathlib.Path(__file__).parents[2]

class WidgetTests(unittest.TestCase):
    def test_embedded_widget_is_sandboxed_and_has_no_hardware_dependencies(self):
        objects = json.loads(subprocess.check_output(['plutil','-convert','json','-o','-',root/'Fandy.xcodeproj/project.pbxproj']))['objects']
        targets = {v['name']:v for v in objects.values() if v['isa']=='PBXNativeTarget'}
        self.assertIn('FandyWidget', list(targets))
        widget = targets['FandyWidget']
        self.assertEqual(widget['packageProductDependencies'], [])
        app = targets['Fandy']
        self.assertTrue(any(objects[f]['fileRef']==widget['productReference'] for p in app['buildPhases']
            if objects[p].get('dstSubfolderSpec')=='13' for f in objects[p]['files']))
        def entitlements(name):
            return plistlib.loads((root/'Config'/f'{name}.entitlements').read_bytes())
        w = entitlements('FandyWidget')
        self.assertTrue(w['com.apple.security.app-sandbox'])
        self.assertEqual(w['com.apple.security.application-groups'],entitlements('Fandy')['com.apple.security.application-groups'])

    def test_package_rejects_mismatched_group_and_unsandboxed_widget(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('package',root/'Scripts/package-dmg.py')
        package = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(package)
        group = 'TEST.is.dsr.fandy.readings'
        app = {'com.apple.security.application-groups':[group]}
        widget = dict(app, **{'com.apple.security.app-sandbox':True})
        package.validate_widget_access('TEST', group, app, widget)
        for bad in [app, dict(widget, **{'com.apple.security.application-groups':['wrong']})]:
            with self.assertRaises(ValueError):
                package.validate_widget_access('TEST', group, app, bad)

    def test_widget_exposes_per_instance_configuration(self):
        source = (root/'Sources/FandyWidget/FandyWidget.swift').read_text()
        self.assertIn('AppIntentConfiguration(', source)
        self.assertNotIn('style: .time',source)
        self.assertIn('WidgetConfigurationIntent',source)

    def test_medium_offers_extra_sensor_instead_of_temperature_mode(self):
        source = (root/'Sources/FandyWidget/FandyWidget.swift').read_text()
        self.assertIn('Switch(.widgetFamily)', source)
        small, medium = source.split('Case(.systemSmall)',1)[1].split('DefaultCase',1)
        medium = medium.split('struct StatusEntry',1)[0]
        self.assertIn(r'\.$temperatures',small)
        self.assertNotIn(r'\.$extraSensor',small)
        self.assertIn(r'\.$extraSensor',medium)
        self.assertNotIn(r'\.$temperatures',medium)
