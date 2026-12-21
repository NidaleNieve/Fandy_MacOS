import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).parents[2]


class WidgetTimelineTests(unittest.TestCase):
    def test_expiry_does_not_schedule_another_provider_request(self):
        # Compile the extension with a test entry point. SwiftPM only builds the host.
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            widget = (ROOT / 'Sources/FandyWidget/FandyWidget.swift').read_text()
            (folder / 'Widget.swift').write_text(widget.replace('@main struct FandyWidget', 'struct FandyWidget'))
            (folder / 'Check.swift').write_text("""
import Foundation
import WidgetKit

@main struct Check {
    static func main() {
        let now = Date()
        let options = StatusOptions()
        let reading = DesktopReading(at: now, cpu: 52, gpu: nil, fans: [1510], profile: "System")
        for sample in [reading, nil] {
            let entry = StatusEntry(date: now, sample: sample, options: options)
            let result = StatusProvider.timeline(startingWith: entry)
            guard result.policy == .never else { exit(1) }
            guard result.entries.count == (sample == nil ? 1 : 2),
                  result.entries.last?.sample == nil else { exit(2) }
            if sample != nil {
                guard result.entries.last?.date == now.addingTimeInterval(DesktopReading.lifetime)
                    else { exit(3) }
            }
        }
    }
}
""")
            subprocess.run(['swiftc', '-parse-as-library', ROOT / 'Sources/FandyCore/DesktopReading.swift',
                            folder / 'Widget.swift', folder / 'Check.swift', '-o', folder / 'check'],
                           check=True, timeout=120)
            subprocess.run([folder / 'check'], check=True, timeout=15)
