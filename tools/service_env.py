"""Give the app's XPC services the library paths that run-in-darling.sh gives Safari. usage: service_env.py <app bundle>

launchd starts these services with a clean environment, so it is added to the local copy of each Info.plist.
"""

import os
import plistlib
import sys

app = sys.argv[1]
F = '/Applications/' + os.path.basename(app.rstrip('/')) + '/Contents/Frameworks'
done = 0
for d, dirs, _ in os.walk(app):
    for n in dirs:
        p = os.path.join(d, n, 'Contents/Info.plist')
        if not n.endswith('.xpc') or not os.path.exists(p):
            continue
        with open(p, 'rb') as f:
            info = plistlib.load(f)
        info.setdefault('XPCService', {}).setdefault('EnvironmentVariables', {}).update(
            {
                'DYLD_FRAMEWORK_PATH': F,
                'DYLD_LIBRARY_PATH': F,
                'DYLD_INSERT_LIBRARIES': '/usr/local/lib/libsafari_compat.dylib',
                'SOW_SERVICE': n[:-4],
            }
        )
        with open(p, 'wb') as f:
            plistlib.dump(info, f, sort_keys=False)
        done += 1
print('prepared', done, 'XPC services')
