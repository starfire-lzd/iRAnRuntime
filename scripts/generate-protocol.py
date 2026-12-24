#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""从分领域协议表生成 C 与 Java 的小端消息编解码。"""
import argparse
import json
from pathlib import Path
import re

TYPES = {
    'u8': ('uint8_t', 'int', 1, 'b.get() & 0xff', '(byte)'),
    'u16': ('uint16_t', 'int', 2, 'b.getShort() & 0xffff', '(short)'),
    'i16': ('int16_t', 'int', 2, 'b.getShort()', '(short)'),
    'u32': ('uint32_t', 'int', 4, 'b.getInt()', ''),
    'i32': ('int32_t', 'int', 4, 'b.getInt()', ''),
    'u64': ('uint64_t', 'long', 8, 'b.getLong()', ''),
    'f32': ('float', 'float', 4, 'b.getFloat()', ''),
    'f64': ('double', 'double', 8, 'b.getDouble()', ''),
}


def unique_object(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError(f'Duplicate schema key: {name}')
        result[name] = value
    return result


def load_schema(paths, c_prefix="HL"):
    constants, messages, names = {}, [], set()
    shared_magics = set()
    for path in sorted(paths, key=lambda path: path.name):
        document = json.loads(path.read_text(), object_pairs_hook=unique_object)
        shared_magics.update(frozenset(group) for group in document.get('sharedMagics', []))
        for name, value in document.get('constants', {}).items():
            if not re.fullmatch(re.escape(c_prefix) + r'_[A-Z][A-Z0-9_]*', name) or not isinstance(value, int) or not 0 <= value <= 0xffffffff:
                raise ValueError(f'Invalid constant: {name}')
            if name in constants:
                raise ValueError(f'Duplicate constant: {name}')
            constants[name] = value
        for message in document.get('messages', []):
            name = message['name']
            if not re.fullmatch(r'[A-Z][A-Za-z0-9]*', name) or name in names:
                raise ValueError(f'Invalid or duplicate message: {name}')
            names.add(name)
            messages.append(message)
    magics = {}
    for name, value in constants.items():
        if name.endswith('_MAGIC'):
            previous = magics.get(value)
            if previous is not None and frozenset((name, previous)) not in shared_magics:
                raise ValueError(f'Duplicate magic: {name}, {previous}')
            magics[value] = name
    for message in messages:
        seen = {}
        for field in message['fields']:
            name, kind = field['name'], field['type']
            if not re.fullmatch(r'[a-z][A-Za-z0-9]*', name) or name in seen:
                raise ValueError(f'Invalid or duplicate field: {name}')
            if kind not in TYPES and kind != 'bytes':
                raise ValueError(f'Unknown field type: {kind}')
            if kind == 'bytes':
                if 'count' in field:
                    if value_of(field['count'], constants) < 0:
                        raise ValueError(f'Negative byte count: {name}')
                else:
                    factors = length_fields(field)
                    if not factors or any(seen.get(item) not in ('u8', 'u16', 'u32') for item in factors):
                        raise ValueError(f'Byte length must refer to prior unsigned fields: {name}')
                    if value_of(field.get('lengthMultiplier', 1), constants) < 0:
                        raise ValueError(f'Negative byte multiplier: {name}')
            seen[name] = kind
    return constants, messages


def value_of(value, constants):
    return constants[value] if isinstance(value, str) else value


def length_fields(field):
    return field.get('lengthFields', [field['lengthField']] if 'lengthField' in field else [])


def snake(name):
    return re.sub(r'(?<!^)(?=[A-Z])', '_', name).upper()


def length_code(field, constants, language, target, fail):
    name = field['name']
    if 'count' in field:
        return [f'    {target} {name}Size = {value_of(field["count"], constants)};']
    maximum = value_of(field.get('maxLength', 0x7fffffff), constants)
    multiplier = value_of(field.get('lengthMultiplier', 1), constants)
    lines = [f'    {target} {name}Size = {multiplier};',
             f'    if ({name}Size > {maximum}) {fail}']
    for factor in length_fields(field):
        expr = f'(uint64_t)value->{factor}' if language == 'c' else f'Integer.toUnsignedLong(value.{factor})'
        lines += [f'    if ({expr} && {name}Size > {maximum} / {expr}) {fail}' if language == 'c' else
                  f'    if ({expr} != 0 && {name}Size > {maximum}L / {expr}) {fail}',
                  f'    {name}Size *= {expr};']
    return lines


def checks(field, constants, language):
    kind, name = field['type'], field['name']
    expr = f'value->{name}' if language == 'c' else f'value.{name}'
    if language == 'java' and kind == 'u32':
        expr = f'Integer.toUnsignedLong({expr})'
    bounds = dict(field)
    if language == 'java' and kind in ('u8', 'u16', 'i16'):
        bounds.setdefault('min', -32768 if kind == 'i16' else 0)
        bounds.setdefault('max', 255 if kind == 'u8' else 65535 if kind == 'u16' else 32767)
    lines = []
    for key, operator in [('min', '<'), ('max', '>'), ('equal', '!=')]:
        if key in bounds:
            value = value_of(bounds[key], constants)
            if language == 'java' and kind == 'u64':
                comparison = {'min': '< 0', 'max': '> 0', 'equal': '!= 0'}[key]
                lines.append(f'Long.compareUnsigned({expr}, 0x{value & 0xffffffffffffffff:016x}L) {comparison}')
                continue
            literal = str(value)
            if language == 'java' and isinstance(value, int) and (value > 2147483647 or value < -2147483648):
                literal += 'L'
            lines.append(f'{expr} {operator} {literal}')
    return lines


C_HELPERS = r'''
uint64_t hl_get_uint(const uint8_t *data, size_t bytes) {
    uint64_t value = 0;
    for (size_t i = 0; i < bytes; ++i) value |= (uint64_t)data[i] << (8 * i);
    return value;
}
void hl_put_uint(uint8_t *data, uint64_t value, size_t bytes) {
    for (size_t i = 0; i < bytes; ++i) data[i] = (uint8_t)(value >> (8 * i));
}
'''


def c_message(message, constants):
    name, fields = message['name'], message['fields']
    minimum = sum(TYPES[field['type']][2] if field['type'] != 'bytes' else value_of(field.get('count', 0), constants) for field in fields)
    types = [f'#define HL_{snake(name)}_MIN_BYTES 0x{minimum:08x}', f'typedef struct HL_{name} {{']
    types += [f'    {TYPES[f["type"]][0] if f["type"] != "bytes" else "const uint8_t *"} {f["name"]};' for f in fields]
    types += [f'}} HL_{name};', '']
    out = [f'size_t hl_size_{name}(const HL_{name} *value) {{',
           '    if (!value) return 0;', '    size_t size = 0;']
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += length_code(field, constants, 'c', 'size_t', 'return 0;')
            out += [f'    if ({key}Size > SIZE_MAX - size) return 0;', f'    size += {key}Size;']
        else:
            out += [f'    if ({condition}) return 0;' for condition in checks(field, constants, 'c')]
            out += [f'    size += {TYPES[kind][2]};']
    out += ['    return size;', '}', '', f'size_t hl_read_{name}(const uint8_t *data, size_t length, HL_{name} *value) {{',
            '    if (!data || !value) return 0;', '    size_t position = 0;']
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += length_code(field, constants, 'c', 'size_t', 'return 0;')
            out += [f'    if ({key}Size > length - position) return 0;',
                    f'    value->{key} = data + position;', f'    position += {key}Size;']
        else:
            width = TYPES[kind][2]
            out += [f'    if ({width} > length - position) return 0;']
            if kind.startswith('f'):
                out += [f'    uint{width * 8}_t {key}Bits = (uint{width * 8}_t)hl_get_uint(data + position, {width});',
                        f'    memcpy(&value->{key}, &{key}Bits, {width});']
            else:
                out += [f'    value->{key} = ({TYPES[kind][0]})hl_get_uint(data + position, {width});']
            out += [f'    position += {width};']
    out += [f'    return hl_size_{name}(value) == position ? position : 0;', '}', '',
            f'size_t hl_write_{name}(uint8_t *data, size_t capacity, const HL_{name} *value) {{',
            f'    size_t size = hl_size_{name}(value);',
            '    if (!data || !size || size > capacity) return 0;', '    size_t position = 0;']
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += length_code(field, constants, 'c', 'size_t', 'return 0;')
            out += [f'    if ({key}Size && !value->{key}) return 0;', f'    if ({key}Size) memcpy(data + position, value->{key}, {key}Size);', f'    position += {key}Size;']
        else:
            width = TYPES[kind][2]
            if kind.startswith('f'):
                out += [f'    uint{width * 8}_t {key}Bits;', f'    memcpy(&{key}Bits, &value->{key}, {width});',
                        f'    hl_put_uint(data + position, {key}Bits, {width});']
            else:
                out += [f'    hl_put_uint(data + position, (uint64_t)value->{key}, {width});']
            out += [f'    position += {width};']
    out += ['    return position;', '}', '']
    return types, out


def java_message(message, constants):
    name, fields = message['name'], message['fields']
    minimum = sum(TYPES[f['type']][2] if f['type'] != 'bytes' else value_of(f.get('count', 0), constants) for f in fields)
    out = [f'    public static final int {snake(name)}_MIN_BYTES = {minimum};', f'    public static final class {name} {{']
    for field in fields:
        kind, key = field['type'], field['name']
        suffix = f' = new byte[{value_of(field.get("count", 0), constants)}]' if kind == 'bytes' else ''
        out += [f'        public {TYPES[kind][1] if kind != "bytes" else "byte[]"} {key}{suffix};']
    out += ['    }', '', f'    public static int size{name}({name} value) {{',
            '        if (value == null) throw new IllegalArgumentException("Missing message");', '        long size = 0;']
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += ['    ' + line for line in length_code(field, constants, 'java', 'long', 'throw new IllegalArgumentException("Byte length exceeds limit");')]
            out += [f'        size += {key}Size;']
        else:
            out += [f'        if ({condition}) throw new IllegalArgumentException("Invalid {key}");' for condition in checks(field, constants, 'java')]
            out += [f'        size += {TYPES[kind][2]};']
    out += ['        if (size > Integer.MAX_VALUE) throw new IllegalArgumentException("Message too large");',
            '        return (int)size;', '    }', '',
            f'    public static {name} read{name}(byte[] data, int offset, int length) {{',
            '        if (data == null || offset < 0 || length < 0 || offset > data.length - length) throw new IllegalArgumentException("Invalid message bounds");',
            '        java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(data, offset, length).order(java.nio.ByteOrder.LITTLE_ENDIAN);',
            f'        {name} value = new {name}();']
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += ['    ' + line for line in length_code(field, constants, 'java', 'long', 'throw new IllegalArgumentException("Byte length exceeds limit");')]
            out += [f'        if ({key}Size > b.remaining()) throw new IllegalArgumentException("Truncated {key}");',
                    f'        value.{key} = new byte[(int){key}Size];', f'        b.get(value.{key});']
        else:
            out += [f'        if (b.remaining() < {TYPES[kind][2]}) throw new IllegalArgumentException("Truncated {key}");',
                    f'        value.{key} = {TYPES[kind][3]};']
    out += [f'        size{name}(value);', '        return value;', '    }', '',
            f'    public static byte[] write{name}({name} value) {{',
            f'        java.nio.ByteBuffer b = java.nio.ByteBuffer.allocate(size{name}(value)).order(java.nio.ByteOrder.LITTLE_ENDIAN);']
    suffixes = {1: '', 2: 'Short', 4: 'Int', 8: 'Long'}
    for field in fields:
        key, kind = field['name'], field['type']
        if kind == 'bytes':
            out += ['    ' + line for line in length_code(field, constants, 'java', 'long', 'throw new IllegalArgumentException("Byte length exceeds limit");')]
            out += [f'        if (value.{key} == null || value.{key}.length != {key}Size) throw new IllegalArgumentException("Invalid {key} length");', f'        b.put(value.{key});']
        else:
            suffix = 'Float' if kind == 'f32' else 'Double' if kind == 'f64' else suffixes[TYPES[kind][2]]
            out += [f'        b.put{suffix}({TYPES[kind][4]}value.{key});']
    return out + ['        return b.array();', '    }', '']


def save(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists() or path.read_text() != text:
        path.write_text(text)


def generate(paths, header, java, c_prefix="HL", java_class="HostLinkProtocol"):
    if not re.fullmatch(r'[A-Z][A-Z0-9_]*', c_prefix):
        raise ValueError('Invalid C prefix')
    if not re.fullmatch(r'[A-Z][A-Za-z0-9]*', java_class):
        raise ValueError('Invalid Java class')
    constants, messages = load_schema(paths, c_prefix)
    c = ['// SPDX-License-Identifier: GPL-3.0-or-later', '#pragma once',
         '#include <stdint.h>', '#include <stddef.h>', '']
    c += [f'#define {name} 0x{value:08x}' for name, value in constants.items()]
    definitions = C_HELPERS.strip().splitlines() + ['']
    j = ['// SPDX-License-Identifier: GPL-3.0-or-later', 'package dev.iosruntime.ikernel;', '',
         f'public final class {java_class} {{', f'    private {java_class}() {{}}', '']
    j += [f'    public static final int {name[len(c_prefix) + 1:]} = 0x{value:08x};' for name, value in constants.items()]
    for message in messages:
        types, functions = c_message(message, constants)
        c += types
        definitions += functions
        j += java_message(message, constants)
    declarations = [line[:-2] + ';' for line in definitions
                    if re.match(r'^(?:uint64_t|void|size_t) [a-z][A-Za-z0-9_]*\(', line)]
    c += ['#ifdef __cplusplus', 'extern "C" {', '#endif', ''] + declarations
    c += ['', '#ifdef __cplusplus', '}', '#endif']
    j += ['}']
    if header:
        def native_text(lines):
            return ('\n'.join(lines) + '\n').replace('HL_', c_prefix + '_').replace('hl_', c_prefix.lower() + '_')
        source = ['// SPDX-License-Identifier: GPL-3.0-or-later',
                  f'#include "{header.name}"', '#include <string.h>', ''] + definitions
        save(header, native_text(c))
        save(header.with_suffix('.c'), native_text(source))
    if java:
        save(java, '\n'.join(j) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--schema', action='append', type=Path, required=True)
    parser.add_argument('--c-prefix', default='HL')
    parser.add_argument('--java-class', default='HostLinkProtocol')
    parser.add_argument('--header', type=Path)
    parser.add_argument('--java', type=Path)
    args = parser.parse_args()
    if not args.header and not args.java:
        parser.error('Specify --header and/or --java')
    generate(args.schema, args.header, args.java, args.c_prefix, args.java_class)


if __name__ == '__main__':
    main()
