from pathlib import Path
import json,sys
root=Path(__file__).parent
page=(root/'console.html').read_text(encoding='utf8')
for key,name in [('__SQL__','setup.sql'),('__EDGE__','index.ts')]:
    page=page.replace(key,json.dumps((root/name).read_text(encoding='utf8')).replace('<','\\u003c'))
Path(sys.argv[1]).write_text(page,encoding='utf8')
