#!/usr/bin/env python3
"""Verify new source-built runtime ingredients; receipt flags are never authority."""
import gzip, hashlib, io, json, os, pathlib, re, shlex, struct, subprocess, tarfile, tempfile
from contextlib import contextmanager

REPO = 'hostwright/hostwright'
WORKFLOW = '.github/workflows/runtime-ingredients.yml'
KIND = 'hostwright.runtime-provenance.v1'
MAX_METADATA = 16 * 1024**2
MAX_SOURCE_INVENTORY = 64 * 1024**2
MAX_FILE = 2 * 1024**3
MAX_FILES = 250000
MAX_SOURCE_ARCHIVE = 8 * 1024**3

@contextmanager
def open_source_archive(source):
    """Inflate one gzip TAR sequentially to a bounded, seekable temporary file."""
    with tempfile.TemporaryFile(mode='w+b') as spool:
        with gzip.open(source, 'rb') as decoded:
            expanded = 0
            while True:
                chunk = decoded.read(1024 * 1024)
                if not chunk:
                    break
                expanded += len(chunk)
                require(expanded <= MAX_SOURCE_ARCHIVE, 'expanded runtime source archive exceeds limit')
                spool.write(chunk)
        spool.flush()
        spool.seek(0)
        with tarfile.open(fileobj=spool, mode='r:') as archive:
            yield archive

def require(condition, message):
    if not condition: raise ValueError(message)

def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':'))+'\n').encode()

def parse(data, *, limit=MAX_METADATA):
    def pairs(items):
        result = {}
        for key, value in items:
            require(key not in result, 'duplicate provenance JSON key')
            result[key] = value
        return result
    require(len(data) <= limit, 'oversized provenance metadata')
    return json.loads(data, object_pairs_hook=pairs)

def path(name):
    require(isinstance(name,str) and name and not name.startswith('/') and '\\' not in name
            and not re.search(r'[\x00-\x1f\x7f]',name) and all(p not in ('', '.', '..') for p in name.split('/')), 'unsafe provenance path')
    return name

def digest(data): return hashlib.sha256(data).hexdigest()

def is_go_cgroup_cpu_max_path(filename):
    """Recognize only Go's cgroup-v2 CPU quota resource path, not arbitrary /sys reads."""
    if not isinstance(filename, str) or not filename.startswith('/sys/fs/cgroup/') or '\\' in filename:
        return False
    if re.search(r'[\x00-\x1f\x7f]', filename):
        return False
    components = filename.split('/')
    return (len(components) >= 5 and components[:4] == ['', 'sys', 'fs', 'cgroup'] and
            components[-1] == 'cpu.max' and
            all(component not in ('', '.', '..') for component in components[1:]))

def is_go_runtime_resource_read(filename, home):
    """Match Go 1.26 runtime resource probes observed in assembler traces."""
    return (re.fullmatch(r'/proc/[0-9]+/(cgroup|mountinfo)', filename) is not None or
            is_go_cgroup_cpu_max_path(filename) or filename in {
                '/sys/kernel/mm/transparent_hugepage/hpage_pmd_size',
                str(pathlib.Path(home) / '.config/go/telemetry/local/weekends'),
                str(pathlib.Path(home) / '.config/go/telemetry/mode')
            })

def bound(record, fetch):
    name = path(record['path'])
    require(re.fullmatch('[a-f0-9]{64}', record['sha256']) is not None, 'invalid evidence digest')
    data = fetch(name)
    require(len(data) <= MAX_FILE and len(data) == record['sizeBytes'] and digest(data) == record['sha256'],
            'evidence bytes mismatch: '+name)
    return data

def substantive(record, fetch):
    data=bound(record,fetch)
    require(data.strip(), 'empty substantive build/license evidence: '+record['path'])
    return data

def validate_schema(value):
    schema=json.loads(pathlib.Path(__file__).with_name('runtime-provenance.schema.json').read_bytes())
    def check(item, rule):
        if '$ref' in rule:rule=schema['$defs'][rule['$ref'].split('/')[-1]]
        if 'oneOf' in rule:
            successes=0
            for option in rule['oneOf']:
                try:check(item,option);successes+=1
                except ValueError:pass
            require(successes==1, 'runtime provenance schema choice mismatch');return
        if 'const' in rule:require(type(item) is type(rule['const']) and item==rule['const'], 'runtime provenance schema constant mismatch')
        kind=rule.get('type')
        require(kind is None or {'object':isinstance(item,dict),'array':isinstance(item,list),
                'string':isinstance(item,str),'integer':type(item) is int}.get(kind,False),
                'runtime provenance schema type mismatch')
        if kind=='object':
            require(all(k in item for k in rule.get('required',[])), 'runtime provenance schema missing field')
            for key,child in rule.get('properties',{}).items():
                if key in item:check(item[key],child)
        elif kind=='array':
            require(len(item)>=rule.get('minItems',0) and len(item)<=rule.get('maxItems',MAX_FILES), 'runtime provenance schema array size')
            for child in item:check(child,rule.get('items',{}))
        elif kind=='string':
            require(len(item)>=rule.get('minLength',0) and ('pattern' not in rule or re.fullmatch(rule['pattern'],item)), 'runtime provenance schema string mismatch')
        elif kind=='integer':require(rule.get('minimum',item)<=item<=rule.get('maximum',item), 'runtime provenance schema integer range')
    check(value,schema)

def argv(record, fetch, tools):
    values=parse(substantive(record,fetch))
    require(isinstance(values,list) and values and all(isinstance(v,str) and v.strip() and '\0' not in v for v in values),
            'missing substantive compiler/linker argv')
    require(values[0] in tools, 'compiler/linker argv tool is not authenticated')
    require(len(values)>1, 'compiler/linker argv has no substantive arguments')
    return values

def toolchain(manifest, fetch):
    tools={}; identities=set()
    for tool in manifest['toolchain']:
        require(tool['identity'] not in identities and tool['executablePath'] not in tools,
                'duplicate authenticated toolchain tool')
        identities.add(tool['identity'])
        require(tool['executablePath'].startswith('/') and '..' not in tool['executablePath'].split('/'), 'unsafe authenticated executable path')
        data=substantive(tool['executable'],fetch)
        require(data.startswith(b'\x7fELF') or data[:4] in (b'\xcf\xfa\xed\xfe',b'\xce\xfa\xed\xfe',b'\xca\xfe\xba\xbe'), 'toolchain lacks actual executable bytes')
        substantive(tool['version'],fetch)
        environment=parse(substantive(tool['environment'],fetch))
        require(isinstance(environment,dict) and environment, 'missing authenticated toolchain environment')
        for library in tool['loadedLibraries']:substantive(library,fetch)
        tools[tool['executablePath']]=tool['executable']['sha256']
    require({'compiler','linker'}<=identities, 'missing authenticated compiler/linker toolchain')
    return tools

REVIEWED_LICENSE_REFS={'LicenseRef-Adam-Costello-Punycode'}


def spdx(expression):
    supported={'0BSD','Apache-2.0','BSD-2-Clause','BSD-3-Clause','MIT','ISC','bzip2-1.0.6','curl','GPL-2.0-only','GPL-2.0-or-later',
               'GPL-3.0-only','GPL-3.0-or-later','LGPL-2.1-only','LGPL-2.1-or-later','LGPL-3.0-only',
               'Zlib','OpenSSL','Unicode-3.0','Unicode-DFS-2016','ICU','MPL-2.0','CC0-1.0','PSF-2.0','SunPro',
               'bcrypt-Solar-Designer','NAIST-2003','LLVM-exception','Swift-exception'} | REVIEWED_LICENSE_REFS
    tokens=re.findall(r'[A-Za-z0-9.-]+|[()]',expression)
    require(''.join(tokens)==re.sub(r'\s','',expression) and tokens, 'malformed SPDX expression')
    cursor=0
    def term():
        nonlocal cursor
        require(cursor<len(tokens), 'incomplete SPDX expression')
        if tokens[cursor]=='(':
            cursor+=1; sequence();require(cursor<len(tokens) and tokens[cursor]==')','unclosed SPDX expression');cursor+=1
        else:
            require(tokens[cursor] in supported-{'LLVM-exception','Swift-exception'}, 'unsupported SPDX identifier');cursor+=1
            if cursor<len(tokens) and tokens[cursor]=='WITH':
                cursor+=1;require(cursor<len(tokens) and tokens[cursor] in {'LLVM-exception','Swift-exception'}, 'unsupported SPDX exception');cursor+=1
    def sequence():
        nonlocal cursor
        term()
        while cursor<len(tokens) and tokens[cursor] in ('AND','OR'):cursor+=1;term()
    sequence();require(cursor==len(tokens), 'invalid SPDX expression');return expression

def producer_binding(producer, source_commit):
    require(re.fullmatch('[a-f0-9]{40}', producer['commit']) is not None and
            producer['commit'] == source_commit and type(producer['runID']) is int and producer['runID'] > 0
            and type(producer['attempt']) is int and producer['attempt'] > 0, 'invalid producer binding')

def authenticate(filename, producer, source_commit):
    """Use the same GitHub trust roots as release promotion, with exact run extensions."""
    producer_binding(producer,source_commit)
    identity = 'https://github.com/'+REPO+'/'+WORKFLOW+'@refs/heads/main'
    command = ['gh','attestation','verify',str(filename),'--repo',REPO,'--hostname','github.com',
               '--signer-digest',source_commit,
               '--source-digest',source_commit,'--source-ref','refs/heads/main',
               '--cert-identity',identity,'--cert-oidc-issuer','https://token.actions.githubusercontent.com',
               '--deny-self-hosted-runners','--format','json']
    # No executable/verifier callback or trusted-root override is accepted from a receipt.
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        result = subprocess.run(command, stdout=stdout, stderr=stderr, timeout=120, check=False,
                                env={k:v for k,v in os.environ.items() if k in
                                     ('PATH','HOME','GH_TOKEN','GITHUB_TOKEN','GH_CONFIG_DIR')})
        require(result.returncode == 0, 'GitHub runtime attestation verification failed')
        stdout.seek(0); values = parse(stdout.read(MAX_METADATA+1))
    require(isinstance(values,list) and values, 'missing verified GitHub attestations')
    expected_run = 'https://github.com/'+REPO+'/actions/runs/'+str(producer['runID'])+'/attempts/'+str(producer['attempt'])
    matched=False
    for value in values:
        verification = value['verificationResult']; cert = verification['signature']['certificate']
        correct=(cert.get('issuer') == 'https://token.actions.githubusercontent.com' and
                cert.get('buildSignerURI') == identity and cert.get('buildSignerDigest') == source_commit and
                cert.get('sourceRepositoryURI') == 'https://github.com/'+REPO and
                cert.get('sourceRepositoryDigest') == source_commit and cert.get('sourceRepositoryRef') == 'refs/heads/main' and
                cert.get('runnerEnvironment') == 'github-hosted' and cert.get('runInvocationURI') == expected_run and
                verification.get('verifiedTimestamps'))
        if not correct:continue
        subjects = verification['statement']['subject']
        actual = digest(pathlib.Path(filename).read_bytes())
        if any(s.get('digest') == {'sha256':actual} for s in subjects):matched=True
    require(matched, 'wrong authenticated runtime producer/run or subject')

def git_object(kind, data):
    return hashlib.sha1(kind.encode()+b' '+str(len(data)).encode()+b'\0'+data).hexdigest()

def apply_patch_bytes(patch_data, contents):
    """Replay ordinary Git unified patches with exact context; no fuzz/commands/links."""
    lines=patch_data.splitlines(keepends=True); index=0; changed=False
    while index<len(lines):
        if not lines[index].startswith(b'--- '):
            require(not lines[index].startswith((b'GIT binary patch',b'new file mode',b'deleted file mode',b'old mode',b'new mode')),
                    'unsupported binary/file-mode source patch')
            index+=1; continue
        old=lines[index][4:].strip().decode(); index+=1
        require(index<len(lines) and lines[index].startswith(b'+++ '), 'missing source patch destination')
        new=lines[index][4:].strip().decode(); index+=1
        require(old.startswith('a/') and new.startswith('b/') and old[2:]==new[2:], 'unsupported source patch path')
        name=path(new[2:]); require(name in contents, 'source patch target missing')
        original=contents[name].splitlines(keepends=True); result=[]; cursor=0; hunks=0
        while index<len(lines) and lines[index].startswith(b'@@ '):
            match=re.match(rb'@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@',lines[index])
            require(match is not None, 'invalid source patch hunk'); index+=1
            start=int(match[1])-1; old_count=int(match[2] or b'1'); new_count=int(match[4] or b'1')
            require(cursor<=start<=len(original), 'source patch hunk overlap/range')
            result+=original[cursor:start]; cursor=start; consumed=produced=0
            while consumed<old_count or produced<new_count:
                require(index<len(lines), 'truncated source patch hunk'); line=lines[index]; index+=1
                require(line[:1] in (b' ',b'+',b'-'), 'unsupported source patch hunk line')
                if line[:1] in (b' ',b'-'):
                    require(cursor<len(original) and original[cursor]==line[1:], 'source patch context mismatch')
                    cursor+=1; consumed+=1
                if line[:1] in (b' ',b'+'):result.append(line[1:]); produced+=1
            require(consumed==old_count and produced==new_count, 'source patch hunk count mismatch'); hunks+=1
        require(hunks>0, 'source patch has no actual hunks')
        contents[name]=b''.join(result+original[cursor:]); changed=True
    require(changed, 'missing actual source patch changes')

BORINGSSL_PIN_PREFIX = (b'This directory is derived from BoringSSL cloned from '
                        b'https://boringssl.googlesource.com/boringssl at revision ')

def verify_embedded_source_pin(data, commit):
    """Require the complete, recognized BoringSSL hash.txt record for this revision."""
    match=re.fullmatch(re.escape(BORINGSSL_PIN_PREFIX)+rb'([a-f0-9]{40})\r?\n?',data)
    require(match is not None and match.group(1).decode()==commit,
            'embedded source pin does not exactly name the captured source commit')

def source_project(project, fetch, project_commits=None):
    """Reconstruct the complete Git tree from actual retained source leaves."""
    commit = bound(project['commitObject'], fetch)
    require(git_object('commit',commit) == project['commit'], 'source commit object mismatch')
    require(commit.splitlines()[0] == b'tree '+project['tree'].encode(), 'source commit tree mismatch')
    inventory = parse(bound(project['inventory'],fetch), limit=MAX_SOURCE_INVENTORY)
    require(isinstance(inventory,list) and 0 < len(inventory) <= MAX_FILES, 'missing complete source inventory')
    leaves = {}; tree = {}; contents={}
    with tarfile.open(fileobj=io.BytesIO(bound(project['archive'],fetch)),mode='r:*') as archive:
        members = archive.getmembers()
        require(len(members) <= MAX_FILES and all(m.isfile() or m.isdir() for m in members), 'unsafe canonical source archive')
        files = {path(m.name):m for m in members if m.isfile()}
        require(len(files) == sum(m.isfile() for m in members), 'duplicate source archive member')
        for record in inventory:
            name = path(record['path']); require(name not in leaves, 'duplicate source leaf')
            require(name in files and files[name].size <= MAX_FILE, 'missing source leaf')
            data = archive.extractfile(files[name]).read()
            require(record['gitMode'] in ('100644','100755','120000') and
                    len(data) == record['sizeBytes'] and digest(data) == record['sha256'] and
                    git_object('blob',data) == record['gitBlobSHA1'], 'source leaf mismatch')
            leaves[name] = record
            contents[name]=data
            node = tree
            for component in name.split('/')[:-1]:
                require(not isinstance(node.get(component),tuple), 'source tree collision')
                node = node.setdefault(component,{})
            require(name.split('/')[-1] not in node, 'source tree collision')
            node[name.split('/')[-1]] = (record['gitMode'],record['gitBlobSHA1'])
        require(set(files) == set(leaves), 'source archive/inventory coverage mismatch')
    submodules=project.get('submodules',[])
    require(len(leaves)+len(submodules)<=MAX_FILES, 'oversized source tree')
    link_paths=set()
    for link in submodules:
        name=path(link['path'])
        require(name not in link_paths and name not in leaves, 'duplicate source submodule path')
        link_paths.add(name)
        require(project_commits is not None and link['project'] in project_commits and
                link['project']!=project['identity'] and
                project_commits[link['project']]==link['commit'], 'submodule lacks exact captured source project')
        require(re.fullmatch('[a-f0-9]{40}',link['commit']) is not None, 'invalid submodule commit')
        node=tree
        for component in name.split('/')[:-1]:
            require(not isinstance(node.get(component),tuple), 'source tree collision')
            node=node.setdefault(component,{})
        require(name.split('/')[-1] not in node, 'source tree collision')
        node[name.split('/')[-1]]=('160000',link['commit'])
    def tree_hash(node):
        entries=[]
        for name,value in node.items():
            mode,oid = ('40000',tree_hash(value)) if isinstance(value,dict) else value
            entries.append((name.encode()+(b'/' if mode=='40000' else b''),
                            mode.encode()+b' '+name.encode()+b'\0'+bytes.fromhex(oid)))
        return git_object('tree',b''.join(v for _,v in sorted(entries)))
    require(tree_hash(tree) == project['tree'], 'incomplete or wrong source Git tree')
    require(project['licenses'] and project['notices'], 'missing source license/notice evidence')
    spdx(project['spdx'])
    for item in project['patches']:
        before=digest(canonical({p:digest(d) for p,d in contents.items()}))
        require(before==item['beforeInventorySHA256'], 'source patch before inventory mismatch')
        require(all(leaves[p]['gitMode']!='120000' for p in contents if ('a/'+p).encode() in bound(item,fetch)),
                'source patch targets retained link')
        apply_patch_bytes(bound(item,fetch),contents)
        require(digest(canonical({p:digest(d) for p,d in contents.items()}))==item['afterInventorySHA256'],
                'source patch after inventory mismatch')
    for name,data in contents.items():leaves[name]=dict(leaves[name],sha256=digest(data),sizeBytes=len(data))
    for item in project['licenses']+project['notices']:
        data=substantive(item,fetch); source_name=path(item['sourcePath'])
        if 'sourceProject' in item or 'embeddedPinPath' in item or 'embeddedCommit' in item:
            require(all(key in item for key in ('sourceProject','embeddedPinPath','embeddedCommit')) and
                    item['sourceProject']!=project['identity'] and
                    re.fullmatch('[a-f0-9]{40}',item['embeddedCommit']) is not None and
                    (project_commits is None or item['sourceProject'] not in project_commits or
                     project_commits[item['sourceProject']]==item['embeddedCommit']),
                    'embedded license lacks an exact captured source project')
            pin_path=path(item['embeddedPinPath'])
            require(pin_path in contents and leaves[pin_path]['gitMode']!='120000' and
                    item['component']==project['identity'] and item['spdx']==project['spdx'],
                    'embedded license source is not bound to the exact source pin')
            verify_embedded_source_pin(contents[pin_path],item['embeddedCommit'])
            continue
        require(source_name in leaves and leaves[source_name]['gitMode']!='120000' and
                leaves[source_name]['sha256']==digest(data) and item['component']==project['identity'] and
                item['spdx']==project['spdx'], 'license/notice is not bound to exact source leaf/component/SPDX')
    if 'LicenseRef-Adam-Costello-Punycode' in project['spdx']:
        data=contents.get('icuSources/common/punycode.cpp',b'')
        retained=any(item['sourcePath']=='icuSources/common/punycode.cpp'
                     for item in project['licenses']+project['notices'])
        require(b'Adam M. Costello' in data and b'irrevocable permission' in data and retained,
                'Punycode LicenseRef lacks its exact source grant evidence')
    return leaves

def verify_embedded_license_documents(projects, fetch):
    """Bind copied embedded license bytes to a captured source pin and its exact source leaf."""
    by_identity={project['identity']:project for project in projects}
    for project in projects:
        for item in project['licenses']+project['notices']:
            if 'sourceProject' not in item:
                continue
            source=by_identity.get(item['sourceProject'])
            require(source is not None and source['commit']==item['embeddedCommit'],
                    'embedded license source project is absent or has the wrong commit')
            matches=[record for record in source['licenses']+source['notices']
                     if record['sourcePath']==item['sourcePath']]
            require(matches, 'embedded license source leaf is not declared by its source project')
            data=substantive(item,fetch)
            require(any(substantive(record,fetch)==data and record['sha256']==item['sha256'] and
                        record['sizeBytes']==item['sizeBytes'] for record in matches),
                    'embedded license bytes differ from the exact captured source leaf')

def elf(data, relocatable=False):
    require(len(data)>=64 and data[:7]==b'\x7fELF\x02\x01\x01', 'expected ELF64 little-endian bytes')
    kind,machine = struct.unpack_from('<HH',data,16)
    require(machine==183 and kind in ((1,) if relocatable else (2,3)), 'wrong ELF architecture/type')
    offset=struct.unpack_from('<Q',data,32)[0]; size,count=struct.unpack_from('<HH',data,54)
    require(count<=65535 and (count==0 or size>=56) and offset+size*count<=len(data), 'invalid ELF program headers')
    require(relocatable or count>0, 'missing executable ELF program headers')
    loads=0
    for index in range(count):
        header=offset+index*size; segment=struct.unpack_from('<I',data,header)[0]
        require(segment not in (2,3), 'dynamic runtime ELF is not the static closure')
        if segment==1:
            file_offset=struct.unpack_from('<Q',data,header+8)[0]
            file_size,memory_size=struct.unpack_from('<QQ',data,header+32)
            require(file_offset+file_size<=len(data) and file_size<=memory_size, 'invalid ELF load segment')
            loads+=1
    require(relocatable or loads>0, 'missing executable ELF load segment')

def arm64_image(data):
    require(len(data)>=64 and data[56:60]==b'ARM\x64', 'expected raw arm64 Linux Image')
    text_offset,image_size,flags,res2,res3,res4=struct.unpack_from('<QQQQQQ',data,8)
    require(image_size>=len(data) and image_size<=MAX_FILE and (flags & ~0xe)==0 and
            res2==res3==res4==0 and text_offset<image_size,
            'invalid arm64 Linux Image header')

def archive_entries(data, *, padding=b'\n'):
    require(data.startswith(b'!<arch>\n'), 'expected actual static archive')
    result=[]; names=b''; offset=8
    while offset<len(data):
        header=data[offset:offset+60]; require(len(header)==60 and header[58:]==b'`\n', 'invalid static archive header')
        size=int(header[48:58]); require(size>=0 and offset+60+size<=len(data), 'invalid static archive member size')
        raw=data[offset+60:offset+60+size]
        require(len(raw)==size, 'truncated static archive')
        name=header[:16].decode().strip()
        if name=='//': names=raw
        elif name not in ('/','/SYM64/'):
            if name.startswith('#1/'):
                length=int(name[3:]); require(0<length<=len(raw), 'invalid extended archive member name')
                name=raw[:length].rstrip(b'\0').decode(); raw=raw[length:]
            elif re.fullmatch('/[0-9]+',name):
                start=int(name[1:]); require(start<len(names), 'invalid archive member name')
                name=names[start:].split(b'/\n',1)[0].decode()
            else: name=name.rstrip('/')
            require(name and not re.search(r'[\x00-\x1f\x7f]',name), 'invalid static archive member name')
            result.append((name,offset,raw))
        offset+=60+size
        if size%2:
            require(offset<len(data) and data[offset:offset+1]==padding, 'invalid static archive padding')
            offset+=1
    return result

def archive_members(data, selected=None, *, padding=b'\n'):
    result={}
    for name,offset,raw in archive_entries(data,padding=padding):
        if name in result:
            require(selected is not None and name not in selected, 'ambiguous duplicate archive member')
        else:result[name]=raw
    return result

def elf_sections(data):
    elf(data,True)
    offset=struct.unpack_from('<Q',data,40)[0]
    size,count,names_index=struct.unpack_from('<HHH',data,58)
    require(count>0 and size>=64 and names_index<count and offset+size*count<=len(data),
            'invalid relocatable ELF section table')
    headers=[struct.unpack_from('<IIQQQQIIQQ',data,offset+i*size) for i in range(count)]
    strings=headers[names_index]
    require(strings[1]==3 and strings[4]+strings[5]<=len(data), 'invalid ELF section names')
    names=data[strings[4]:strings[4]+strings[5]]
    result=set()
    for section in headers[1:]:
        name_offset=section[0]
        require(name_offset<len(names), 'invalid ELF section name offset')
        end=names.find(b'\0',name_offset)
        require(end>name_offset, 'unterminated ELF section name')
        name=names[name_offset:end].decode()
        require(not re.search(r'[\x00-\x1f\x7f]',name), 'invalid ELF section name')
        if section[1]!=8:
            require(section[4]+section[5]<=len(data), 'truncated ELF section')
        result.add((name,section[5]))
    return result

def lld_map_sections(data):
    lines=data.splitlines()
    require(lines and re.fullmatch(r'\s*VMA\s+LMA\s+Size\s+Align\s+Out\s+In\s+Symbol\s*',lines[0]),
            'missing actual LLD map columns')
    out_column=lines[0].index('Out'); in_column=lines[0].index('In',out_column+3)
    symbol_column=lines[0].index('Symbol',in_column+2)
    result={}
    for line in lines[1:]:
        if len(line)<=in_column or line[out_column:in_column].strip() or not line[in_column:symbol_column].strip():
            continue
        value=line[in_column:].strip()
        if ':(' not in value:continue
        if value.startswith('<internal>:'):continue
        match=re.fullmatch(r'(.+):\(([^()]*)\)',value)
        require(match is not None, 'unsupported LLD section row')
        columns=line[:out_column].split()
        require(len(columns)==4 and all(re.fullmatch(r'[0-9a-fA-F]+',part) for part in columns),
                'invalid LLD section dimensions')
        result.setdefault(match[1],set()).add((match[2],int(columns[2],16)))
    return result

def selected_archive_entries(data, member, map_sections, entries=None):
    candidates=[(offset,raw) for name,offset,raw in (entries if entries is not None else archive_entries(data)) if name==member]
    require(candidates, 'selected archive member missing')
    if len(candidates)==1:return candidates
    section_sets=[elf_sections(raw) for _,raw in candidates]
    selected=[]
    for index,candidate in enumerate(section_sets):
        other=set().union(*(sections for i,sections in enumerate(section_sets) if i!=index))
        observed=candidate & map_sections
        unique=(candidate-other) & map_sections
        require(not observed or unique, 'ambiguous selected archive occurrence')
        if unique:selected.append(candidates[index])
    require(selected, 'selected archive occurrence lacks section witness')
    return selected

def lld_map_inputs(data):
    lines=data.splitlines()
    require(lines and re.fullmatch(r'\s*VMA\s+LMA\s+Size\s+Align\s+Out\s+In\s+Symbol\s*',lines[0]),
            'missing actual LLD map columns')
    out_column=lines[0].index('Out'); in_column=lines[0].index('In',out_column+3)
    symbol_column=lines[0].index('Symbol',in_column+2)
    selected=set()
    for line in lines[1:]:
        if len(line)<=in_column or line[out_column:in_column].strip() or not line[in_column:symbol_column].strip():
            continue
        require(':(' in line[in_column:], 'unsupported LLD input row')
        name=line[in_column:].split(':(',1)[0]
        if name=='<internal>':continue
        require(re.fullmatch(r'[^\x00-\x1f\x7f]+\.a\([^()]+\)|[^\x00-\x1f\x7f]+\.o',name),
                'unsupported LLD map input')
        selected.add(name)
    require(selected, 'empty actual LLD selected input set')
    return selected

def expand_response_arguments(arguments, records, fetch, cwd=None):
    responses={}
    for record in records:
        name=record.get('originalPath')
        require(isinstance(name,str) and name and '\0' not in name, 'response file lacks original invocation path')
        require(name not in responses, 'duplicate response file invocation path')
        responses[name]=substantive(record,fetch).decode()
    def expand(values, active):
        result=[]
        for value in values:
            if not value.startswith('@'):
                result.append(value);continue
            name=value[1:]
            if name not in responses and cwd is not None:name=os.path.normpath(os.path.join(cwd,name))
            require(name in responses, 'linker response file was not retained')
            require(name not in active, 'recursive linker response file')
            result.extend(expand(shlex.split(responses[name]),active|{name}))
        return result
    return expand(arguments,set())

def compiler_input_document(record, fetch):
    metadata=record['compilerInputs']
    name=path(metadata['path'])
    document=parse(substantive(metadata,fetch))
    require(isinstance(document,dict) and document.get('objectSHA256')==record['objectSHA256'],
            'compiler input object mismatch')
    require({'objectSHA256','sourceFiles','translationUnits'}<=document.keys()
            and document.keys()<={'objectSHA256','sourceFiles','translationUnits','generatedHeaders','compilerResponseFiles','compilerModuleFiles'},
            'invalid compiler input metadata')
    return document,name.rsplit('/',1)[0]+'/' if '/' in name else ''

NATIVE_SOURCE_ALIASES = {
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/blocksort.c"): ("swift-sdk/bzip2", "blocksort.c"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/bzlib.h"): ("swift-sdk/bzip2", "bzlib.h"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/crctable.c"): ("swift-sdk/bzip2", "crctable.c"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/decompress.c"): ("swift-sdk/bzip2", "decompress.c"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/huffman.c"): ("swift-sdk/bzip2", "huffman.c"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmbzip2/randtable.c"): ("swift-sdk/bzip2", "randtable.c"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmcurl/include/curl/header.h"):
        ("swift-sdk/curl", "include/curl/header.h"),
    ("swift-sdk/swift-project/cmake", "Utilities/cmcurl/include/curl/options.h"):
        ("swift-sdk/curl", "include/curl/options.h"),
}


def native_source_files(record, fetch):
    def sources(values):
        require(isinstance(values,list) and 0<len(values)<=MAX_FILES, 'missing native compiler sources')
        result=set()
        for source in values:
            require(isinstance(source,dict) and {'project','path','sha256'}<=source.keys(), 'invalid native compiler source')
            identity=(path(source['project']),path(source['path']),source['sha256'])
            require(re.fullmatch('[a-f0-9]{64}',identity[2]) is not None, 'invalid native compiler source digest')
            require(identity not in result, 'duplicate native compiler source')
            result.add(identity)
        return result
    compact=sources(record['sourceFiles'])
    document=record
    local=fetch
    if 'compilerInputs' in record:
        require('generatedHeaders' not in record, 'compiler input metadata is duplicated inline')
        document,prefix=compiler_input_document(record,fetch)
        local=lambda name:fetch(prefix+path(name))
        raw_compact=compact
        raw_complete=sources(document['sourceFiles'])
        raw_units=sources(document['translationUnits'])
        require(raw_units<=raw_complete and raw_compact<=raw_complete,
                'compact native sources or translation units are not verified sources')
        require({row[0] for row in raw_compact}=={row[0] for row in raw_complete},
                'compact native source project coverage mismatch')
        require(len(raw_compact)==len({row[0] for row in raw_complete}),
                'compact native sources must name one representative per project')
        require({row[0] for row in raw_compact&raw_units}=={row[0] for row in raw_units},
                'compact native sources omit a translation-unit representative')

        def canonical(rows):
            result=set()
            for project,name,sha in rows:
                target=NATIVE_SOURCE_ALIASES.get((project,name))
                if target is not None:
                    candidate=(target[0],target[1],sha)
                    require(candidate in raw_complete, 'source alias lacks exact pinned upstream match')
                    result.add(candidate)
                else:
                    result.add((project,name,sha))
            return result

        complete=canonical(raw_complete)
        units=canonical(raw_units)
        compact_candidates=canonical(raw_compact)
        compact=set()
        for project in {row[0] for row in compact_candidates}:
            candidates={row for row in compact_candidates if row[0]==project}
            compact.add(min(candidates&units or candidates))
        require(units<=complete and compact<=complete
                and {row[0] for row in compact&units}=={row[0] for row in units},
                'canonical compiler inputs omit source coverage')
        response_files=document.get('compilerResponseFiles',[])
        require(isinstance(response_files,list), 'invalid compiler response-file evidence')
        response_sources=set()
        for response in response_files:
            require(isinstance(response,dict) and isinstance(response.get('originalPath'),str)
                    and pathlib.PurePosixPath(response['originalPath']).is_absolute()
                    and isinstance(response.get('file'),dict)
                    and {'path','sha256','sizeBytes'}<=response['file'].keys(),
                    'invalid compiler response-file record')
            data=bound(response['file'],local)
            response_paths=response.get('sourcePaths')
            require(data and isinstance(response.get('sourceFiles'),list) and isinstance(response_paths,list)
                    and response_paths and all(isinstance(item,str) and pathlib.PurePosixPath(item).is_absolute()
                                               and pathlib.PurePosixPath(item).suffix=='.swift' for item in response_paths)
                    and set(response_paths)<=set(shlex.split(data.decode('utf-8'))),
                    'empty compiler response file or missing sources')
            response_sources.update(canonical(sources(response['sourceFiles'])))
        if response_files:
            require(response_sources==units, 'compiler response-file translation units mismatch')
        module_files=document.get('compilerModuleFiles',[])
        require(isinstance(module_files,list), 'invalid compiler module-file evidence')
        for module in module_files:
            require(isinstance(module,dict) and isinstance(module.get('originalPath'),str)
                    and pathlib.PurePosixPath(module['originalPath']).is_absolute()
                    and pathlib.PurePosixPath(module['originalPath']).suffix in ('.pcm','.pch')
                    and isinstance(module.get('file'),dict)
                    and {'path','sha256','sizeBytes'}<=module['file'].keys(),
                    'invalid compiler module-file record')
            require(bool(bound(module['file'],local)), 'empty compiler module file')
    else:
        complete=compact
    headers=document.get('generatedHeaders',[])
    require(isinstance(headers,list), 'invalid generated-header evidence')
    validated={}
    def retained(item):
        key=(path(item['path']),item['sha256'],item['sizeBytes'])
        if key not in validated:validated[key]=bound(item,local)
        return validated[key]
    for header in headers:
        require(isinstance(header,dict) and isinstance(header.get('originalPath'),str)
                and pathlib.PurePosixPath(header['originalPath']).is_absolute()
                and isinstance(header.get('file'),dict)
                and {'path','sha256','sizeBytes'}<=header['file'].keys(), 'invalid generated-header file evidence')
        data=retained(header['file'])
        require(isinstance(header.get('compilerArguments'),list) and header['compilerArguments']
                and all(isinstance(argument,str) and argument for argument in header['compilerArguments'])
                and isinstance(header.get('cwd'),str) and pathlib.PurePosixPath(header['cwd']).is_absolute()
                and isinstance(header.get('evidence'),dict), 'missing generated-header compiler metadata')
        evidence=header.get('retainedEvidence')
        require(isinstance(evidence,list) and evidence and all(isinstance(item,dict)
                and isinstance(item.get('file'),dict) and {'path','sha256','sizeBytes'}<=item['file'].keys()
                for item in evidence), 'missing retained generated-header compiler evidence')
        for item in evidence:require(retained(item['file']).strip(), 'empty retained compiler evidence')
        if header.get('kind')=='empty-header':
            require(not data and not header.get('matchingSources'), 'empty native header has content or attribution')
        if header.get('kind')=='generated-source-input':
            require(pathlib.PurePosixPath(header['originalPath']).name=='cmake_pch.h.c'
                    and data==b'/* generated by CMake */\n' and not header.get('matchingSources'),
                    'unverified generated precompiled-header source')
        if header.get('kind')=='copied-source-input':
            require(pathlib.PurePosixPath(header['originalPath']).suffix in
                    ('.c','.cc','.cpp','.mm','.m','.S','.s','.swift') and data,
                    'invalid copied compiler source input')
        if header.get('kind')=='generated-template-source-input':
            source_paths=header.get('sourcePaths')
            require(pathlib.PurePosixPath(header['originalPath']).suffix in ('.swift','.mm') and data
                    and isinstance(source_paths,list) and source_paths
                    and all(isinstance(item,str) and pathlib.PurePosixPath(item).is_absolute()
                            and pathlib.PurePosixPath(item).suffix in ('.gyb','.swift') for item in source_paths)
                    and set(source_paths)==({item.decode('utf-8') for item in
                        re.findall(rb'// ###sourceLocation\(file: "([^"\n]+\.(?:gyb|swift))"',data)}
                        | {item.decode('utf-8') for item in
                           re.findall(rb'// original-source-range: ([^\s:]+\.(?:gyb|swift)):\d+:\d+',data)})
                    and canonical(sources(header.get('sourceFiles',[])))<=complete,
                    'invalid generated Swift source location evidence')
        if header.get('kind')=='sdk-configuration-input':
            require(pathlib.PurePosixPath(header['originalPath']).name=='SDKSettings.json'
                    and isinstance(parse(data),dict) and not header.get('matchingSources'),
                    'unverified SDK configuration input')
        if 'matchingSources' in header or header.get('kind') in ('copied-header','copied-source-input'):
            matches=canonical(sources(header.get('matchingSources')))
            require(matches<=complete and all(row[2]==digest(data) for row in matches), 'copied native header source mismatch')
    ordered=[]
    emitted=set()
    for source in document['sourceFiles']:
        project,name,sha=path(source['project']),path(source['path']),source['sha256']
        target=NATIVE_SOURCE_ALIASES.get((project,name))
        if target is not None:project,name=target
        row=(project,name,sha)
        if row in complete and row not in emitted:
            ordered.append(dict(project=project,path=name,sha256=sha))
            emitted.add(row)
    require(len(ordered)==len(complete), 'canonical source list lost compiler inputs')
    return ordered

def link_closure(link, output, projects, fetch, tools=None):
    elf(output)
    require(link['outputSHA256']==digest(output), 'link output mismatch')
    require(tools is not None, 'missing authenticated linker toolchain')
    map_data=substantive(link['map'],fetch).decode()
    selected=lld_map_inputs(map_data)
    require(selected and selected=={r['mapInput'] for r in link['selectedInputs']},
            'link map/member ledger coverage mismatch')
    section_rows=lld_map_sections(map_data)
    require(selected==set(section_rows), 'link map section/input coverage mismatch')
    require(link['commands'] and link['responseFiles'], 'missing actual linker commands/response files')
    commands=[argv(record,fetch,tools) for record in link['commands']]
    if all('originalPath' in record for record in link['responseFiles']):
        commands=[expand_response_arguments(command,link['responseFiles'],fetch,link.get('workingDirectory')) for command in commands]
    require(any(any('-Map' in arg or '--Map' in arg for arg in command[1:]) for command in commands), 'linker argv lacks actual map capture')
    for record in link['responseFiles']:substantive(record,fetch)
    archive_cache={}; parsed_archives={}; expected={}; covered={}; archive_digests={}; ledger=set()
    for record in link['selectedInputs']:
        data=bound(record['file'],fetch)
        input_file=record['mapInput'].split('(',1)[0]
        require(pathlib.PurePosixPath(input_file).name==pathlib.PurePosixPath(record['file']['path']).name,
                'selected map/archive file identity mismatch')
        if 'member' in record:
            require(record['mapInput'].endswith('('+record['member']+')'), 'archive member/map mismatch')
            key=record['mapInput']; file_sha=record['file']['sha256']
            require(key not in archive_digests or archive_digests[key]==file_sha,
                    'selected map input binds different archives')
            archive_digests[key]=file_sha
            if key not in expected:
                if file_sha not in parsed_archives:parsed_archives[file_sha]=archive_entries(data)
                archive_cache[key]=selected_archive_entries(data,record['member'],section_rows[key],parsed_archives[file_sha])
                expected[key]={offset for offset,_ in archive_cache[key]}
            if len(archive_cache[key])>1:
                require('archiveOffset' in record, 'selected duplicate requires archive occurrence offset')
            offset=record.get('archiveOffset',archive_cache[key][0][0])
            require(offset in expected[key], 'selected archive occurrence offset mismatch')
            data=next(raw for entry_offset,raw in archive_cache[key] if entry_offset==offset)
            covered.setdefault(key,set()).add(offset)
            identity=(key,offset)
        else:
            require('archiveOffset' not in record, 'standalone input has archive offset')
            identity=(record['mapInput'],None)
        require(identity not in ledger, 'duplicate selected input ledger entry')
        ledger.add(identity)
        require(digest(data)==record['objectSHA256'], 'selected object mismatch'); elf(data,True)
        require(record['sourceFiles'], 'selected object has no compiled-source attribution')
        for source in native_source_files(record,fetch):
            require(source['project'] in projects and source['path'] in projects[source['project']], 'selected source missing')
            leaf=projects[source['project']][source['path']]
            require(leaf['gitMode']!='120000' and leaf['sha256']==source['sha256'], 'selected source attribution mismatch')
    require(expected==covered, 'selected archive occurrence ledger coverage mismatch')

def go_build_metadata(output):
    magic=b'\xff Go buildinf:'; offset=output.find(magic)
    require(offset>=0 and offset%16==0 and output.find(magic,offset+1)<0 and offset+32<=len(output), 'missing unique Go build info')
    require(output[offset+14]==8, 'wrong Go build info pointer size')
    require(output[offset+15]&2, 'unsupported pointer-based Go build info')
    def string(position):
        length=shift=0
        for _ in range(10):
            require(position<len(output), 'truncated Go build info'); byte=output[position]; position+=1
            length|=(byte&127)<<shift
            if byte<128:
                require(length<=MAX_METADATA and position+length<=len(output), 'oversized Go build info')
                return output[position:position+length],position+length
            shift+=7
        raise ValueError('invalid Go build info length')
    version,position=string(offset+32); info,_=string(position)
    require(len(info)>=32, 'Go compiler version/build info mismatch')
    info=info[16:-16].decode(); modules=[]; settings={}
    for line in info.splitlines():
        fields=line.split('\t')
        if fields[0] in ('mod','dep'):
            require(len(fields) in (3,4) and all(fields[1:3]), 'invalid Go module build info')
            entry=fields[1:3]
            if len(fields)==4 and fields[3]:entry.append(fields[3])
            else:require(fields[0]=='mod' and fields[2]=='(devel)', 'missing Go dependency checksum')
            modules.append(entry)
        elif fields[0] == 'build':
            require(len(fields) == 2 and '=' in fields[1], 'invalid Go build setting')
            key, value = fields[1].split('=', 1)
            require(key and key not in settings, 'duplicate or empty Go build setting')
            settings[key] = value
        require(not line.startswith('=>'), 'unverified Go module replacement')
    return version.decode(),modules,settings

def go_build_info(output):
    version, modules, _ = go_build_metadata(output)
    return version, modules

def go_build_settings(output):
    return go_build_metadata(output)[2]

GO_DIST_GENERATED_SOURCES = {
    ("go-runtime", "src/internal/runtime/sys/zversion.go"):
        ("go1.26.5", "f69c03727973664529c2e6fa2d2c53b2d3440c887938d0d9b22254f7984052f2"),
}

def generated_go_source(project, source_path, source_sha256, go_version):
    """Classify the version file generated by the pinned Go distribution build."""
    expected = GO_DIST_GENERATED_SOURCES.get((project, source_path))
    require(expected is not None and expected == (go_version, source_sha256),
            'unsupported generated Go source input')
    return dict(generator='go tool dist', goVersion=go_version)

def verify_go_source_record(source, projects, go_version):
    if 'generatedSource' in source:
        require(source['generatedSource'] == generated_go_source(
            source['project'], source['path'], source['sha256'], go_version),
            'invalid generated Go source provenance')
    else:
        require(source['project'] in projects and source['path'] in projects[source['project']] and
                projects[source['project']][source['path']]['sha256']==source['sha256'],
                'Go compiled source mismatch')

def go_capture(record, output, fetch, tools):
    capture=parse(substantive(record,fetch))
    prefix=record['path'].rsplit('/',1)[0]+'/' if '/' in record['path'] else ''
    def local(name):return fetch(prefix+path(name))
    require(capture['kind']=='hostwright.go-build-capture.v1', 'wrong Go build capture')
    require(bound(capture['payload'],local)==output, 'Go captured payload mismatch')
    command=capture['command']
    require(command[1]=='build' and '-a' in command and '-gcflags=all=-buildid=' in command and
            tools.get(command[0])==capture['executable']['sha256'], 'Go driver/tool policy mismatch')
    substantive(capture['executable'],local);substantive(capture['collector'],local)
    environment=parse(substantive(capture['environment'],local))
    fixed_environment={'GOOS':'linux','GOARCH':'arm64','CGO_ENABLED':'0','GOENV':'off','GOFLAGS':'',
                       'GOWORK':'off','GOTOOLCHAIN':'local','GOEXPERIMENT':'','GOTELEMETRY':'off','LANG':'C','TZ':'UTC'}
    require(all(environment.get(k)==v for k,v in fixed_environment.items()) and
            re.fullmatch(r'[1-9][0-9]?',environment['GOMAXPROCS']) and int(environment['GOMAXPROCS'])<=64, 'unsafe Go build environment')
    observed=parse(substantive(capture['goEnvironment'],local))
    require(observed['GOVERSION']==go_build_info(output)[0] and
            all(observed.get(k)==fixed_environment[k] for k in ('GOOS','GOARCH','CGO_ENABLED','GOWORK','GOEXPERIMENT')), 'Go observed environment mismatch')
    wrapper=capture['toolExec'];substantive(wrapper['interpreter'],local)
    require(tools.get(wrapper['interpreterPath'])==wrapper['interpreter']['sha256'], 'unauthenticated Go capture interpreter')
    expected_wrapper=shlex.join([wrapper['interpreterPath'],wrapper['collectorPath'],'tool','--output',wrapper['output'],'--'])
    require(command==[command[0],'build','-a','-p='+environment['GOMAXPROCS'],'-work','-x','-mod=readonly',
                      '-trimpath','-buildvcs=false','-gcflags=all=-buildid=','-toolexec='+expected_wrapper,
                      '-ldflags=-buildid= -s -w','-o',wrapper['output']+'/payload','.'], 'unexpected Go build command or collector')
    for item in capture['lockedInputs'].values():bound(item,local)
    commands=[parse(substantive(item,local)) for item in capture['commands']]
    require(commands, 'missing Go captured commands')
    tool_environment=dict(fixed_environment,GOENV='')
    # Go exports the resolved environment-file path and telemetry mode to child tools.
    tool_environment.pop('GOTELEMETRY')
    compiled={}; assembled={}; links=[]; input_tables={}
    def flag(args,key):
        values=[args[i+1] for i,v in enumerate(args[:-1]) if v==key]
        require(len(values)==1, 'missing or ambiguous Go '+key+' argument')
        return values[0]
    def absolute(item):
        require(isinstance(item,str) and item.startswith('/') and '\\' not in item and
                '..' not in item.split('/') and not re.search(r'[\x00-\x1f\x7f]',item), 'unsafe Go build input path')
        return item
    def table(items):
        result={}
        for item in items:
            name=absolute(item['originalPath'])
            require(name not in result, 'duplicate Go build input path')
            bound(item['file'],local);result[name]=item['file']
        return result
    for item in commands:
        args=item['argv'];name=pathlib.PurePosixPath(args[0]).name
        require(item['exitCode']==0 and tools.get(args[0])==item['executable']['sha256'], 'failed or unauthenticated Go tool invocation')
        require(item['collector']['path']==wrapper['collectorPath'] and item['collector']['file']==capture['collector'], 'Go invocation used a different collector')
        require(all(item['environment'].get(k)==value for k,value in tool_environment.items()) and
                item['environment'].get('GOTELEMETRY') in ('off','local') and
                item['environment'].get('GOROOT')==('' if name=='link' and '-o' in args else observed['GOROOT']), 'Go tool environment differs from build policy')
        substantive(item['executable'],local)
        require(name in ('compile','asm','link'), 'unsupported captured Go tool')
        inputs=table(item['inputs']);outputs=table(item.get('outputs',[]))
        input_tables[id(item)]=inputs
        if '-o' not in args:
            require(args[1:]==['-V=full'] and not outputs, 'unrecognized Go tool probe')
            continue
        target=flag(args,'-o');require(target in outputs, 'Go command output is not retained')
        require(item['package'] and item['environment'].get('TOOLEXEC_IMPORTPATH')==item['package'], 'Go command package mismatch')
        if name=='compile':
            require('-embedcfg' not in args, 'Go embedded inputs need explicit provenance support')
            require(item['package'] not in compiled, 'duplicate Go package compiler')
            ids=[args[i+1] if value=='-buildid' else value[len('-buildid='):] for i,value in enumerate(args)
                 if value=='-buildid' or value.startswith('-buildid=')]
            require(ids and ids[-1]=='', 'Go compiler must disable archive build ID rewriting')
            compiled[item['package']]=item
        elif name=='asm':assembled.setdefault(item['package'],[]).append(item)
        else:links.append(item)
    require(len(links)==1, 'missing unambiguous captured Go linker')
    link=links[0];link_outputs=table(link['outputs'])
    require(bound(link_outputs[flag(link['argv'],'-o')],local)==output, 'Go link output differs from payload')
    linked={row['package']:row for row in link['packageArchives']}
    require(len(linked)==len(link['packageArchives']) and set(linked)==set(compiled), 'Go compiler/linker package coverage mismatch')
    require(set(assembled)<=set(compiled), 'unlinked Go assembler output')
    for item in commands:
        if '-importcfg' not in item['argv']:
            require(not item['packageArchives'], 'Go archive trace has no import configuration')
            continue
        inputs=input_tables[id(item)];configuration=flag(item['argv'],'-importcfg')
        require(configuration in inputs, 'missing actual Go import configuration')
        packages={}
        for line in bound(inputs[configuration],local).decode().splitlines():
            if line.startswith('packagefile '):
                name,filename=line[len('packagefile '):].split('=',1)
                require(name not in packages, 'duplicate Go import package')
                packages[name]=absolute(filename)
        rows=item['packageArchives']
        require(len(rows)==len(packages) and {row['package']:row['originalPath'] for row in rows}==packages,
                'Go package trace differs from actual import configuration')
        for row in rows:
            require(row['package'] in linked and row['file']==linked[row['package']]['file'] and
                    row['originalPath']==linked[row['package']]['originalPath'], 'Go compiler consumed a different package archive')
            bound(row['file'],local)
    result={}
    for name,compiler in compiled.items():
        inputs=input_tables[id(compiler)];outputs=table(compiler['outputs']);args=compiler['argv']
        archive=bound(outputs[flag(args,'-o')],local)
        members=archive_members(archive,padding=b'\0')
        require(set(members)=={'__.PKGDEF','_go_.o'} and members['__.PKGDEF'].startswith(b'go object ') and
                b'build id "' not in archive, 'unsupported Go compiler archive')
        require(args.count('-pack')==1, 'Go compiler requires an unambiguous source argument list')
        operands=args[args.index('-pack')+1:]
        if operands[:1]==['-asmhdr']:
            require(len(operands)>2 and operands[1] in outputs, 'Go compiler generated header is not retained')
            operands=operands[2:]
        require(operands and len(set(operands))==len(operands) and all(item.endswith('.go') and item.startswith('/') for item in operands) and
                set(operands)=={filename for filename in inputs if filename.endswith('.go')}, 'Go compiler source arguments differ from retained inputs')
        sources={(filename,inputs[filename]['sha256']) for filename in operands}
        additions={}
        for assembly in assembled.get(name,[]):
            args=assembly['argv'];asm_inputs=input_tables[id(assembly)]
            operands=args[args.index('-o')+2:]
            require(operands and len(set(operands))==len(operands) and all(item.endswith('.s') and item.startswith('/') for item in operands) and
                    set(operands)=={filename for filename in asm_inputs if filename.endswith('.s')}, 'Go assembler source arguments differ from retained inputs')
            sources.update((filename,asm_inputs[filename]['sha256']) for filename in operands)
            headers=table(assembly['openedHeaders']);trace=assembly['headerTrace']
            trace_args=trace['argv'];trace_path=absolute(trace['originalPath'])
            require(trace['exitCode']==0 and tools.get(trace_args[0])==trace['executable']['sha256'] and
                    trace_args==[trace_args[0],'-f','-qq','-yy','-s','65535','-e','trace=open,openat,openat2','-o',trace_path,'--',*args], 'Go header tracer/tool mismatch')
            substantive(trace['executable'],local);substantive(trace['version'],local)
            opened=set()
            for line in bound(trace['file'],local).decode().splitlines():
                selected=re.search(r'O_RDONLY.*= [0-9]+<([^<>\n]+)>\s*$',line)
                if not selected:continue
                filename=selected[1]
                if filename in operands:continue
                if is_go_runtime_resource_read(filename, environment['HOME']):continue
                opened.add(filename)
            require(opened==set(headers), 'Go selected headers differ from actual file opens')
            roots={pathlib.PurePosixPath(filename).parent for filename in asm_inputs if filename.endswith('.s')}
            roots.update(pathlib.PurePosixPath(args[i+1]) for i,value in enumerate(args[:-1]) if value=='-I')
            for filename,item in headers.items():
                require(any(pathlib.PurePosixPath(filename).is_relative_to(root) for root in roots), 'Go header escapes source/include roots')
                if filename in outputs and outputs[filename]['sha256']==item['sha256']:continue
                if '-gensymabis' in args and pathlib.PurePosixPath(filename).name=='go_asm.h' and bound(item,local)==b'':continue
                sources.add((filename,item['sha256']))
            asm_outputs=table(assembly['outputs']);target=flag(args,'-o')
            if '-gensymabis' in args:
                require(target in inputs and inputs[target]==asm_outputs[target], 'Go compiler did not consume assembler symbol metadata')
            else:
                member=pathlib.PurePosixPath(target).name[:16]
                require(member not in members, 'duplicate Go assembler archive member')
                members[member]=bound(asm_outputs[target],local)
                raw=members[member]
                header=f'{member:<16}{0:<12}{0:<6}{0:<6}{0o644:<8o}{len(raw):<10}`\n'.encode()
                additions[member]=header+raw+(b'\0' if len(raw)%2 else b'')
        actual=bound(linked[name]['file'],local)
        require(members==archive_members(actual,padding=b'\0'), 'Go linked archive differs from compiler/assembler outputs')
        require(actual.startswith(archive), 'Go compiler archive bytes changed before link')
        suffix=actual[len(archive):];observed=[]
        for member,offset,raw in archive_entries(b'!<arch>\n'+suffix,padding=b'\0'):
            require(member in additions and suffix[offset-8:offset-8+len(additions[member])]==additions[member], 'Go archive pack bytes differ from assembler output')
            observed.append(member)
        require(len(observed)==len(additions) and set(observed)==set(additions) and len(suffix)==sum(map(len,additions.values())), 'Go archive contains untraced packed bytes')
        require(linked[name]['originalPath']==flag(compiler['argv'],'-o'), 'Go link uses a different compiler output path')
        result[name]=dict(archive=linked[name]['file'],sources=sources)
    return result,commands

def go_loader(loader, output, projects, fetch, tools=None):
    elf(output)
    require(digest(output)==loader['outputSHA256'] and loader['project'] in projects and
            loader['goRuntimeProject'] in projects, 'Go loader source/output mismatch')
    version,modules=go_build_info(output)
    require(version==loader['goVersion'], 'Go compiler version/build info mismatch')
    expected=loader['modules']
    require(modules and len(expected)==len(modules) and
            {tuple(m) for m in modules}=={tuple(m['buildInfo']) for m in expected}, 'Go linked module coverage mismatch')
    for module in expected:
        require(module['project'] in projects and module['revision']==loader['moduleRevisions'][module['project']], 'Go linked module revision/source missing')
    require(loader['sourceFiles'] and loader['commands'] and loader['compiler'], 'missing Go compiled source/tool inputs')
    for source in loader['sourceFiles']:
        verify_go_source_record(source, projects, loader['goVersion'])
    require(tools is not None and loader['compiler']['sha256'] in tools.values(), 'missing authenticated Go compiler toolchain')
    substantive(loader['compiler'],fetch)
    for item in loader['commands']:argv(item,fetch,tools)
    captured,commands=go_capture(loader['buildCapture'],output,fetch,tools)
    capture=parse(substantive(loader['buildCapture'],fetch))
    collector_source=projects[loader['project']].get('scripts/release/capture-go-build.py',{})
    require(collector_source.get('gitMode') in ('100644','100755') and
            collector_source.get('sha256')==capture['collector']['sha256'] and
            collector_source.get('sizeBytes')==capture['collector']['sizeBytes'], 'Go collector does not match the accepted source commit')
    require(sorted(canonical(parse(bound(item,fetch))) for item in loader['commands'])==
            sorted(canonical(item['argv']) for item in commands), 'Go command list differs from build capture')
    trace=parse(substantive(loader['packageTrace'],fetch))
    component_projects={m['project'] for m in expected}|{loader['goRuntimeProject']}
    require(isinstance(trace,list) and trace and {r['project'] for r in trace}==component_projects,
            'missing actual Go compiled package trace')
    require(len(trace)==len(captured) and {item['package'] for item in trace}==set(captured), 'Go package trace/link coverage mismatch')
    for package in trace:
        require(package['sourceFiles'] and package['archive'], 'Go compiled package lacks source/archive trace')
        actual=captured[package['package']]
        require(package['archive']['sha256']==actual['archive']['sha256'] and
                {(item['originalPath'],item['sha256']) for item in package['sourceFiles']}==actual['sources'],
                'Go package source/archive trace differs from actual build')
        package_members=archive_members(substantive(package['archive'],fetch),padding=b'\0')
        require('__.PKGDEF' in package_members and package_members['__.PKGDEF'].startswith(b'go object '),
                'Go package trace lacks actual compiler archive metadata')
        source_projects={source['project'] for source in package['sourceFiles']}
        require(package['project'] in source_projects and source_projects<=component_projects,
                'Go package source component coverage mismatch')
        for source in package['sourceFiles']:
            verify_go_source_record(source, projects, loader['goVersion'])
    require({canonical(item) for item in loader['sourceFiles']}==
            {canonical(item) for package in trace for item in package['sourceFiles']}, 'Go loader source inventory differs from package trace')

SDK_RECOVERY_KIND = 'hostwright.runtime-sdk-recovery.v1'


def sdk_recovery_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location('runtime_sdk_carrier', pathlib.Path(__file__).with_name('prepare-sdk-native-carrier.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def evidence_identity(value):
    if isinstance(value, dict):
        result = {key: evidence_identity(child) for key, child in value.items()}
        if {'path', 'sha256', 'sizeBytes'} <= result.keys():
            result['path'] = 'retained-evidence'
        return result
    return [evidence_identity(child) for child in value] if isinstance(value, list) else value


def sdk_recovery_closure(link, mapping, fetch, module):
    def attribution(row):
        value = {key: child for key, child in row.items() if key != 'mapInput'}
        value['sourceFiles'] = sorted(value['sourceFiles'], key=lambda source: (source['project'], source['path']))
        return evidence_identity(value)
    rows = {}
    for row in mapping['sourceMap']:
        rows.setdefault(row['objectSHA256'], []).append(row)
    allowed_members = {(row['identity'], row['objectSHA256']) for row in mapping['carrierMembers']['members']}
    allowed_headers = {canonical(source) for row in mapping['sourceMap'] + mapping['headerInputs']
                       for source in native_source_files(row, fetch) if source['project'].startswith('swift-sdk/')}
    selected, headers = [], {}
    for actual in link['selectedInputs']:
        identity = module.sdk_identity(actual['mapInput'])
        sources = native_source_files(actual, fetch)
        sdk_sources = [source for source in sources if source['project'].startswith('swift-sdk/')]
        if identity is not None:
            require((identity, actual['objectSHA256']) in allowed_members,
                    'current SDK member is outside the recovered original closure')
            observed = {key: value for key, value in actual.items()
                        if key not in ('file', 'mapInput', 'archiveOffset', 'member', 'sdkRecoverySHA256')}
            require(any(attribution(observed) == attribution(row)
                        for row in rows.get(actual['objectSHA256'], [])),
                    'current SDK member attribution differs from recovered evidence')
            selected.append(dict(mapInput=actual['mapInput'], identity=identity, objectSHA256=actual['objectSHA256']))
        else:
            for source in sdk_sources:
                require(canonical(source) in allowed_headers, 'current SDK header is outside recovered source closure')
                headers[canonical(source)] = source
    require(selected, 'recovered SDK mode has no actual selected SDK members')
    return dict(selectedMembers=sorted(selected, key=lambda row: (row['mapInput'], row['objectSHA256'])),
                headerSources=[headers[key] for key in sorted(headers)])


def verify_sdk_recovery(links, source_projects, fetch, source_commit, require_authentication=True):
    active = any('sdkRecovery' in link or 'sdkRecoveryMode' in link or
                 any('sdkRecoverySHA256' in row for row in link['selectedInputs']) for link in links)
    if not active:
        return
    require(all('sdkRecovery' in link and 'sdkRecoveryMode' in link for link in links),
            'missing SDK recovery proof or mode')
    require(len({path(link['path']) for link in links}) == len(links), 'ambiguous SDK recovery link paths')
    module = sdk_recovery_module()
    owners = [link for link in links if 'sharedProofLink' not in link['sdkRecovery']]
    require(len(owners) == 1, 'SDK recovery requires exactly one shared proof owner')
    owner = owners[0]
    for link in links:
        if link is not owner:
            reference = link['sdkRecovery']
            require(set(reference) == {'kind', 'sharedProofLink', 'selectedClosure'}
                    and reference['kind'] == SDK_RECOVERY_KIND and reference['sharedProofLink'] == owner['path'],
                    'conflicting SDK recovery shared proof reference')
    envelope = {key: value for key, value in owner['sdkRecovery'].items() if key != 'selectedClosure'}
    require(set(envelope) == {'kind', 'issuer', 'proof', 'issuerAttestation', 'retainedEvidence', 'sourceProjectAliases'}
            and envelope['kind'] == SDK_RECOVERY_KIND, 'invalid SDK recovery proof contract')
    producer_binding(envelope['issuer'], source_commit)
    proof_bytes = bound(envelope['proof'], fetch)
    proof = parse(proof_bytes)
    require(proof.get('kind') == module.KIND and proof.get('status') == 'authenticated-selected-sdk-not-release-qualified'
            and proof.get('preparedForSource') == source_commit, 'SDK recovery is not prepared for the current source')
    table = {}
    for row in envelope['retainedEvidence']:
        name = path(row['originalPath'])
        require(set(row) == {'originalPath', 'file'} and name not in table, 'duplicate or invalid SDK recovery alias')
        table[name] = row['file']
    require(set(table) == set(proof['files']), 'SDK recovery retained evidence coverage mismatch')
    for name, reference in table.items():
        require(reference['sha256'] == proof['files'][name], 'SDK recovery alias differs from attested bytes')
        bound(reference, fetch)
    local = lambda name: bound(table[path(name)], fetch)
    resolution = parse(bound(proof['resolution'], local))
    original_producer = proof['carrierProducer']
    require(module.N.R.select(resolution['originalRun'], resolution['originalJobs'], resolution['originalArtifacts'],
                             original_producer['runID'], original_producer['attempt']) == resolution
            and resolution['producer'] == original_producer and resolution['artifact'] == proof['artifact'],
            'SDK recovery original carrier resolution mismatch')
    require(set(proof['subjects']) == set(module.N.SUBJECTS), 'SDK recovery original subject coverage mismatch')
    subjects = {key: bound(records['subject'], local) for key, records in proof['subjects'].items()}
    attestation = envelope['issuerAttestation']
    require(set(attestation) == {'subject', 'bundle', 'verification'} and attestation['subject'] == envelope['proof'],
            'SDK recovery issuer subject mismatch')
    with tempfile.TemporaryDirectory(prefix='sdk-recovery-auth-') as directory:
        directory = pathlib.Path(directory)
        for key, records, producer, reader in [
                ('current', attestation, envelope['issuer'], fetch),
                *[(key, records, original_producer, local) for key, records in proof['subjects'].items()]]:
            subject = directory / (key + '.json')
            bundle = directory / (key + '.sigstore.jsonl')
            subject.write_bytes(bound(records['subject'], reader))
            bundle.write_bytes(bound(records['bundle'], reader))
            bound(records['verification'], reader)
            if require_authentication:
                module.N.verify_attestation(subject, bundle, producer)
    checksums = module.N.checksums(subjects['checksums'])
    for key in ('nativeManifest', 'sourceMap'):
        require(checksums[module.N.SUBJECTS[key]] == digest(subjects[key]), 'SDK recovery original subjects conflict')
    for name in ('sdk-producer.json', 'sdk-reuse.json', 'swift-static-sdk.tar.gz'):
        require(checksums['evidence/' + name] == digest(local(name)), 'SDK recovery original carrier bytes changed')
    original = parse(subjects['nativeManifest'])
    require(original['sourceCommit'] == original_producer['commit']
            and original['status'] == 'prepared-not-release-qualified', 'SDK recovery original native source mismatch')
    sdk_producer = parse(local('sdk-producer.json'))
    comparison = proof['compileComparison']
    require(comparison['kind'] == module.S.KIND and comparison['status'] == 'compatible-not-release-qualified'
            and comparison['producer'] == {'commit': sdk_producer['commit']} and comparison['sourceCommit'] == source_commit
            and comparison['sourceInventory'] is None and proof['originalSDKProducer'] == sdk_producer,
            'SDK recovery current compile comparison source mismatch')
    compile_inputs = comparison['compileInputs']
    require(set(compile_inputs) == {'sha256', 'files'} and compile_inputs['files']
            and all(re.fullmatch('[a-f0-9]{64}', value) for value in compile_inputs['files'].values())
            and digest(json.dumps(compile_inputs['files'], sort_keys=True, separators=(',', ':')).encode()) == compile_inputs['sha256'],
            'SDK recovery compile comparison digest mismatch')
    archive = local('swift-static-sdk.tar.gz')
    module.validate_sdk_chain(sdk_producer, parse(local('sdk-reuse.json')), original_producer, digest(archive), comparison)
    mapping = parse(local('sdk-object-sources.json'))
    original_map = parse(subjects['sourceMap'])
    original_by_row = {canonical(module.N.rebase(row, 'source-map/')): row for row in original_map}
    require(len({canonical(row) for row in mapping['headerInputs']}) == len(mapping['headerInputs'])
            and all(canonical(row) in original_by_row for row in mapping['headerInputs']),
            'SDK recovery header row lacks original attribution')
    original_fetch = lambda name: local('source-map/' + path(name))
    with tempfile.NamedTemporaryFile() as sdk_file:
        sdk_file.write(archive); sdk_file.seek(0)
        rows, headers, members = module.select_rows(original, original_map, sdk_file.name, original_fetch,
            [original_by_row[canonical(row)] for row in mapping['headerInputs']])
    expected_mapping = dict(kind='hostwright.sdk-object-sources.v1', status='partial-not-release-qualified', unresolved=[],
        sourceMap=module.N.rebase(rows, 'source-map/'), headerInputs=module.N.rebase(headers, 'source-map/'),
        carrierMembers=dict(kind=module.MEMBERS_KIND, sdkArchiveSHA256=digest(archive), members=members))
    require(mapping == expected_mapping, 'SDK recovery selected original closure changed')
    original_projects = [project for project in original['sourceProjects'] if project['identity'].startswith('swift-sdk/')]
    require(parse(local('prepared-sdk/projects.json')) == module.N.rebase(original_projects, 'original/'),
            'SDK recovery prepared original projects changed')
    current = {project['identity']: project for project in source_projects if project['identity'].startswith('swift-sdk/')}
    aliases = {row['identity']: row['sourceProject'] for row in envelope['sourceProjectAliases']}
    require(len(aliases) == len(envelope['sourceProjectAliases']) and aliases == current
            and set(current) == {project['identity'] for project in original_projects}, 'SDK recovery source project alias coverage mismatch')
    for project in original_projects:
        require(evidence_identity(project) == evidence_identity(current[project['identity']]),
                'SDK recovery current source project differs from original bytes')
    require(proof['scope'] == dict(selectedSDKRows=len(rows), selectedMemberBindings=len(members),
        headerOnlyRows=len(headers), preparedSDKProjects=len(original_projects), fullSDKInventoryAvailable=False),
        'SDK recovery partial scope changed')
    mode = dict(kind=module.MEMBERS_KIND, sdkArchiveSHA256=digest(archive))
    for link in links:
        require(link['sdkRecoveryMode'] == mode, 'SDK recovery mode/archive mismatch')
        for selected in link['selectedInputs']:
            relevant = module.sdk_identity(selected['mapInput']) is not None or any(
                source['project'].startswith('swift-sdk/') for source in native_source_files(selected, fetch))
            require(selected.get('sdkRecoverySHA256') == envelope['proof']['sha256'] if relevant
                    else 'sdkRecoverySHA256' not in selected, 'missing or conflicting SDK recovery member marker')
        # The mapping's references remain relative to the original recovery root.
        mapped = module.N.rebase(mapping, '')
        def joined(name):
            return local(name) if name in table else fetch(name)
        require(link['sdkRecovery']['selectedClosure'] == sdk_recovery_closure(link, mapped, joined, module),
                'SDK recovery current selected closure changed')


def verify(manifest_data, runtime, payloads, fetch, source_commit, require_authentication=True):
    manifest=parse(manifest_data)
    validate_schema(manifest)
    require(manifest_data==canonical(manifest) and manifest['kind']==KIND and manifest['schemaVersion']==1
            and manifest['sourceCommit']==source_commit and manifest['closureMode']==('authenticated-native-reuse' if 'nativeReuse' in manifest else 'new-source-build'), 'wrong runtime provenance contract')
    require(runtime.get('kind')=='hostwright.runtime-license-inventory.v1' and runtime.get('schemaVersion')==1,
            'wrong runtime license inventory')
    assets=runtime.get('assets',[])
    require(len(assets)==3 and {a['identity'] for a in assets}==
            {'kata-linux-kernel','apple-vminit-oci','hostwright-netfilter-loader'}, 'runtime license asset coverage mismatch')
    require(runtime.get('status')=='qualified' and all(a.get('status')=='qualified' and
            a.get('blockers')==[] and a.get('licenseExpression') and
            set(re.findall(r'LicenseRef-[A-Za-z0-9.-]+',a['licenseExpression']))<=REVIEWED_LICENSE_REFS
            for a in assets), 'unresolved runtime license evidence')
    require(manifest['runtimeInventorySHA256']==digest(canonical(runtime)), 'runtime license inventory bytes mismatch')
    expected={path(r['path']):r for r in manifest['payloads']}
    require(len(expected)==len(manifest['payloads']) and set(expected)==set(payloads) and 0<len(expected)<=4096, 'runtime subject coverage mismatch')
    producer=manifest['producer']
    require(type(require_authentication) is bool, 'invalid authentication mode')
    producer_binding(producer,source_commit)
    for name,data in payloads.items():bound(expected[name],lambda _,data=data:data)
    if require_authentication:
        with tempfile.TemporaryDirectory() as temporary:
            temporary=pathlib.Path(temporary); item=temporary/'runtime-provenance.json'; item.write_bytes(manifest_data)
            authenticate(item,producer,source_commit)
            for index,(name,data) in enumerate(payloads.items()):
                item=temporary/('payload-'+str(index)); item.write_bytes(data); authenticate(item,producer,source_commit)
    if "nativeReuse" in manifest:
        import importlib.util
        spec = importlib.util.spec_from_file_location("native_reuse", pathlib.Path(__file__).with_name("verify-native-reuse.py"))
        reuse = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reuse)
        reuse.verify_composition(manifest, fetch, source_commit, require_authentication)
    projects={}
    project_commits={p['identity']:p['commit'] for p in manifest['sourceProjects']}
    for project in manifest['sourceProjects']:
        require(project['identity'] not in projects, 'duplicate source project')
        projects[project['identity']]=source_project(project,fetch,project_commits)
    verify_embedded_license_documents(manifest['sourceProjects'],fetch)
    require(projects, 'missing complete corresponding sources')
    tools=toolchain(manifest,fetch)
    native_source_commit = manifest['nativeReuse']['producer']['commit'] if 'nativeReuse' in manifest else source_commit
    verify_sdk_recovery(manifest['oci']['links'], manifest['sourceProjects'], fetch, native_source_commit, require_authentication)
    oci=manifest['oci']; prefix=path(oci['prefix'])
    require(prefix=='share/hostwright/containerization/vminit' and
            manifest['kernel']['payloadPath'].startswith('share/hostwright/containerization/kernel/') and
            manifest['loader']['path']=='share/hostwright/containerization/guest/hostwright-netfilter',
            'wrong runtime asset namespace')
    visited={prefix+'/index.json',prefix+'/oci-layout',path(manifest['kernel']['payloadPath']),path(manifest['loader']['path'])}
    def blob(descriptor):
        require(re.fullmatch('sha256:[a-f0-9]{64}',descriptor['digest']) is not None, 'invalid immutable OCI descriptor')
        name=prefix+'/blobs/sha256/'+descriptor['digest'][7:]
        require(name in payloads and digest(payloads[name])==descriptor['digest'][7:] and
                len(payloads[name])==descriptor['size'], 'OCI descriptor/payload mismatch')
        visited.add(name)
        return payloads[name]
    require(parse(payloads[prefix+'/oci-layout'])=={'imageLayoutVersion':'1.0.0'}, 'wrong OCI layout')
    index=parse(payloads[prefix+'/index.json']); require(index.get('schemaVersion')==2 and
        index.get('mediaType')=='application/vnd.oci.image.index.v1+json' and len(index['manifests'])==1, 'ambiguous or wrong OCI index schema/media type')
    require(index['manifests'][0].get('mediaType') in ('application/vnd.oci.image.index.v1+json','application/vnd.oci.image.manifest.v1+json'), 'wrong OCI descriptor media type')
    image=parse(blob(index['manifests'][0]))
    if 'manifests' in image:
        require(image.get('schemaVersion')==2 and image.get('mediaType')=='application/vnd.oci.image.index.v1+json' and len(image['manifests'])==1 and
                image['manifests'][0].get('mediaType')=='application/vnd.oci.image.manifest.v1+json', 'ambiguous OCI platform manifest'); image=parse(blob(image['manifests'][0]))
    require(image.get('schemaVersion')==2 and image.get('mediaType')=='application/vnd.oci.image.manifest.v1+json' and
            image['config'].get('mediaType')=='application/vnd.oci.image.config.v1+json', 'wrong OCI manifest/config schema/media type')
    config=parse(blob(image['config'])); require(config.get('architecture')=='arm64' and config.get('os')=='linux', 'wrong OCI target')
    require(len(image['layers'])==1, 'unsupported multi-layer closure')
    # Additional layers require ordered overlay/whiteout verification before this profile can admit them.
    require(image['layers'][0].get('mediaType') in ('application/vnd.oci.image.layer.v1.tar','application/vnd.oci.image.layer.v1.tar+gzip'), 'unsupported OCI layer media type')
    layer=blob(image['layers'][0]); require(visited==set(payloads), 'unexpected or missing runtime closure payload'); extracted={}; regular={}
    compressed=image['layers'][0]['mediaType'].endswith('+gzip')
    require(compressed==(layer[:2]==b'\x1f\x8b'), 'OCI layer compression/media type mismatch')
    import gzip
    uncompressed=hashlib.sha256(); total=0
    with (gzip.GzipFile(fileobj=io.BytesIO(layer)) if compressed else io.BytesIO(layer)) as stream:
        while True:
            chunk=stream.read(1024*1024)
            if not chunk:break
            total+=len(chunk);require(total<=4*1024**3, 'oversized uncompressed OCI layer');uncompressed.update(chunk)
    require(config.get('rootfs')=={'type':'layers','diff_ids':['sha256:'+uncompressed.hexdigest()]}, 'OCI config/rootfs diff ID mismatch')
    with tarfile.open(fileobj=io.BytesIO(layer),mode='r:gz' if compressed else 'r:') as archive:
        members=archive.getmembers(); require(len(members)<=MAX_FILES, 'oversized OCI layer inventory')
        names=set()
        for member in members:
            name=path(member.name.rstrip('/')); require(name not in names, 'duplicate OCI layer member'); names.add(name)
            require(not name.startswith('proc/self/exe/'), 'OCI entry descends through the runtime symlink')
            if member.issym():
                require(name=='proc/self/exe' and member.linkname=='sbin/vminitd' and member.size==0,
                        'unsupported OCI layer symlink')
            else:
                require(member.isfile() or member.isdir(), 'unsupported OCI layer special entry')
            if member.isfile():
                require(member.size<=MAX_FILE, 'oversized OCI payload'); data=archive.extractfile(member).read()
                regular[name]=data
                if data.startswith(b'\x7fELF'): extracted[name]=data
    links={l['path']:l for l in oci['links']}
    require(len(links)==len(oci['links']), 'duplicate OCI link path')
    require(set(links)==set(extracted) and {'sbin/vminitd','sbin/vmexec'}<=set(links), 'OCI ELF/link closure coverage mismatch')
    files={f['path']:f for f in oci['files']}
    require(len(files)==len(oci['files']) and set(files)==set(regular), 'OCI regular file attribution coverage mismatch')
    for name,data in regular.items():
        record=files[name];require(record['sha256']==digest(data) and record['sizeBytes']==len(data), 'OCI file attribution bytes mismatch')
        if name in extracted:
            require(record['type']=='elf', 'wrong OCI file classification')
            components={s['project'] for item in links[name]['selectedInputs']
                        for s in native_source_files(item, fetch)}
        else:
            require(record['type']=='source-copy', 'unsupported generated/unattributed non-ELF OCI file')
            source=record['source'];require(source['project'] in projects and source['path'] in projects[source['project']] and
                projects[source['project']][source['path']]['gitMode']!='120000' and
                projects[source['project']][source['path']]['sha256']==digest(data)==source['sha256'], 'non-ELF OCI source attribution mismatch')
            components={source['project']}
        require(set(record['components'])==components and len(record['components'])==len(components), 'OCI file component attribution mismatch')
    for name,data in extracted.items(): link_closure(links[name],data,projects,fetch,tools)
    kernel=manifest['kernel']; require(kernel['project'] in projects, 'kernel source project missing')
    kernel_data=payloads[path(kernel['payloadPath'])]; arm64_image(kernel_data)
    require(digest(kernel_data)==kernel['outputSHA256'] and kernel['patches'] is not None, 'kernel build output mismatch')
    kernel_project=next(p for p in manifest['sourceProjects'] if p['identity']==kernel['project'])
    require({(r['path'],r['sha256']) for r in kernel['patches']}==
            {(r['path'],r['sha256']) for r in kernel_project['patches']}, 'kernel applied patch/source inventory mismatch')
    compiler=next(t for t in manifest['toolchain'] if t['identity']=='compiler')
    require(kernel['compiler']['sha256']==compiler['executable']['sha256'], 'kernel compiler not bound to authenticated compiler toolchain')
    config=substantive(kernel['config'],fetch)
    require(b'CONFIG_ARM64=y' in config, 'kernel config lacks actual target configuration')
    substantive(kernel['compiler'],fetch);argv(kernel['commands'],fetch,tools)
    for record in kernel['patches']:substantive(record,fetch)
    loader=manifest['loader']; require(loader['path'] in payloads, 'loader payload missing')
    revisions={p['identity']:p['commit'] for p in manifest['sourceProjects']}
    if loader.get('format')=='go-buildinfo-v1':
        require(revisions.get(loader['project'])==source_commit, 'loader differs from accepted release source commit')
        require(loader['moduleRevisions']=={m['project']:revisions[m['project']] for m in loader['modules']}, 'Go module revision does not bind complete source commit')
        go_loader(loader,payloads[loader['path']],projects,fetch,tools)
        loader_components={loader['project'],loader['goRuntimeProject']}|{m['project'] for m in loader['modules']}
    else:
        attributed={s['project'] for record in loader['selectedInputs'] for s in record['sourceFiles']}
        require(any(revisions.get(p)==source_commit for p in attributed), 'loader differs from accepted release source commit')
        link_closure(loader,payloads[loader['path']],projects,fetch,tools)
        loader_components=attributed
    component_sets={'kata-linux-kernel':{kernel['project']},'hostwright-netfilter-loader':loader_components,
                    'apple-vminit-oci':{c for record in files.values() for c in record['components']}}
    source_records={p['identity']:p for p in manifest['sourceProjects']}
    require(set(manifest['licensing'])==set(component_sets), 'runtime licensing asset coverage mismatch')
    for asset in assets:
        mappings=manifest['licensing'][asset['identity']]
        require(len(mappings)==len(component_sets[asset['identity']]) and {m['project'] for m in mappings}==component_sets[asset['identity']], 'runtime licensing component coverage mismatch')
        expressions=[]
        for mapping in mappings:
            project=source_records[mapping['project']]
            require(mapping['spdx']==project['spdx'] and set(mapping['licenses'])=={r['path'] for r in project['licenses']} and
                    set(mapping['notices'])=={r['path'] for r in project['notices']}, 'runtime licensing exact source/SPDX mapping mismatch')
            expressions.append(spdx(mapping['spdx']))
        expressions=sorted(set(expressions)); expression=expressions[0] if len(expressions)==1 else '('+' AND '.join('('+e+')' for e in expressions)+')'
        require(asset['licenseExpression']==expression, 'runtime SPDX expression differs from actual component mapping')
    return {'kind':KIND,'sourceCommit':source_commit,'manifestSHA256':digest(manifest_data),'payloadCount':len(payloads)}

def verify_source_bundle(archive, source_commit, product_payloads=None):
    members=archive.getmembers()
    require(len(members)<=MAX_FILES, 'oversized provenance source bundle')
    files={}
    for member in members:
        name=path(member.name.rstrip('/'))
        require(name not in files, 'duplicate provenance bundle member')
        files[name]=member
    def fetch(name):
        name=path(name)
        require(name in files and files[name].isfile() and files[name].size<=MAX_FILE,
                'missing regular provenance evidence: '+name)
        return archive.extractfile(files[name]).read()
    runtime=parse(fetch('licenses/runtime-license-inventory.json'))
    data=fetch('runtime-provenance/manifest.json'); manifest=parse(data)
    source_payloads={r['path']:fetch('runtime-provenance/payloads/'+path(r['path'])) for r in manifest['payloads']}
    if product_payloads is not None:
        require(source_payloads==product_payloads, 'actual product/runtime source payload mismatch')
    return verify(data,runtime,source_payloads,fetch,source_commit)

if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser()
    parser.add_argument('--source-archive',type=pathlib.Path,required=True)
    parser.add_argument('--source-commit',required=True)
    parser.add_argument('--expected-archive-sha256',required=True)
    args=parser.parse_args()
    require(re.fullmatch('[a-f0-9]{40}',args.source_commit) is not None, 'invalid accepted source commit')
    require(not args.source_archive.is_symlink() and args.source_archive.is_file(), 'unsafe source archive')
    with args.source_archive.open('rb') as stream:
        require(hashlib.file_digest(stream,'sha256').hexdigest()==args.expected_archive_sha256, 'source archive hash mismatch')
    with open_source_archive(args.source_archive) as archive:
        print(json.dumps(verify_source_bundle(archive,args.source_commit),sort_keys=True))
