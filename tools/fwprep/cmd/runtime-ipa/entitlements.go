// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"encoding/asn1"
	"encoding/binary"
	"errors"
	"strings"
	"time"

	"github.com/blacktop/go-plist"
)

// Read the selected executable's declaration; provisioning profiles describe
// allowed capabilities and are not the application's requested entitlements.
func developerEntitlements(executable []byte) ([]byte, error) {
	if err := checkMach(executable); err != nil {
		return nil, err
	}
	data, err := machSlice(executable)
	if err != nil {
		return nil, err
	}
	position := 32
	for i := uint32(0); i < binary.LittleEndian.Uint32(data[16:]); i++ {
		command := binary.LittleEndian.Uint32(data[position:])
		size := binary.LittleEndian.Uint32(data[position+4:])
		if command == 0x1d {
			if size < 16 {
				return nil, errors.New("truncated code signature command")
			}
			offset := uint64(binary.LittleEndian.Uint32(data[position+8:]))
			length := uint64(binary.LittleEndian.Uint32(data[position+12:]))
			if offset > uint64(len(data)) || length > uint64(len(data))-offset {
				return nil, errors.New("invalid code signature bounds")
			}
			declared, err := signatureEntitlements(data[offset : offset+length])
			if err != nil {
				return nil, err
			}
			capabilities := make(map[string]interface{})
			for key, value := range declared {
				if strings.HasPrefix(key, "com.apple.developer.") {
					capabilities[key] = value
				}
			}
			if len(capabilities) == 0 {
				return nil, nil
			}
			return plist.Marshal(capabilities, plist.BinaryFormat)
		}
		position += int(size)
	}
	return nil, nil
}

func signatureEntitlements(data []byte) (map[string]interface{}, error) {
	if len(data) < 12 || binary.BigEndian.Uint32(data) != 0xfade0cc0 {
		return nil, errors.New("invalid embedded code signature")
	}
	length := uint64(binary.BigEndian.Uint32(data[4:]))
	count := uint64(binary.BigEndian.Uint32(data[8:]))
	if length < 12 || length > uint64(len(data)) || count > (length-12)/8 {
		return nil, errors.New("invalid embedded signature index")
	}
	data = data[:length]
	var xml, der []byte
	for i := uint64(0); i < count; i++ {
		index := data[12+i*8:]
		slot, offset := binary.BigEndian.Uint32(index), uint64(binary.BigEndian.Uint32(index[4:]))
		if slot != 5 && slot != 7 {
			continue
		}
		if offset > uint64(len(data))-8 {
			return nil, errors.New("invalid entitlement blob offset")
		}
		blob := data[offset:]
		size := uint64(binary.BigEndian.Uint32(blob[4:]))
		if size < 8 || size > uint64(len(blob)) {
			return nil, errors.New("invalid entitlement blob length")
		}
		magic := binary.BigEndian.Uint32(blob)
		if slot == 5 && magic == 0xfade7171 {
			xml = blob[8:size]
		}
		if slot == 7 && magic == 0xfade7172 {
			der = blob[8:size]
		}
	}
	if xml != nil {
		var declared map[string]interface{}
		_, err := plist.Unmarshal(xml, &declared)
		return declared, err
	}
	if der != nil {
		var root asn1.RawValue
		rest, err := asn1.Unmarshal(der, &root)
		if err != nil {
			return nil, err
		}
		if len(rest) != 0 {
			return nil, errors.New("trailing DER entitlement data")
		}
		value, err := entitlementValue(root)
		if err != nil {
			return nil, err
		}
		declared, ok := value.(map[string]interface{})
		if !ok {
			return nil, errors.New("expected DER entitlement dictionary")
		}
		return declared, nil
	}
	return nil, nil
}

func entitlementDictionary(data []byte) (map[string]interface{}, error) {
	result := make(map[string]interface{})
	for len(data) != 0 {
		var pair, key, value asn1.RawValue
		remaining, err := asn1.Unmarshal(data, &pair)
		if err != nil {
			return nil, err
		}
		if pair.Class != asn1.ClassUniversal || pair.Tag != asn1.TagSequence {
			return nil, errors.New("invalid DER entitlement pair")
		}
		bytes, err := asn1.Unmarshal(pair.Bytes, &key)
		if err != nil {
			return nil, err
		}
		if key.Class != asn1.ClassUniversal || key.Tag != asn1.TagUTF8String {
			return nil, errors.New("invalid DER entitlement key")
		}
		rest, err := asn1.Unmarshal(bytes, &value)
		if err != nil {
			return nil, err
		}
		if len(rest) != 0 {
			return nil, errors.New("invalid DER entitlement value")
		}
		decoded, err := entitlementValue(value)
		if err != nil {
			return nil, err
		}
		result[string(key.Bytes)] = decoded
		data = remaining
	}
	return result, nil
}

func entitlementValue(value asn1.RawValue) (interface{}, error) {
	if value.Class == asn1.ClassApplication && value.Tag == 16 {
		var version int
		rest, err := asn1.Unmarshal(value.Bytes, &version)
		if err != nil {
			return nil, err
		}
		if version != 1 {
			return nil, errors.New("unsupported DER entitlement version")
		}
		var dictionary asn1.RawValue
		rest, err = asn1.Unmarshal(rest, &dictionary)
		if err != nil {
			return nil, err
		}
		if len(rest) != 0 || dictionary.Class != asn1.ClassContextSpecific || dictionary.Tag != 16 {
			return nil, errors.New("invalid DER entitlement root")
		}
		return entitlementDictionary(dictionary.Bytes)
	}
	if value.Class == asn1.ClassContextSpecific && value.Tag == 16 ||
		value.Class == asn1.ClassUniversal && value.Tag == asn1.TagSet {
		return entitlementDictionary(value.Bytes)
	}
	if value.Class == asn1.ClassUniversal && value.Tag == asn1.TagSequence ||
		value.Class == asn1.ClassPrivate && value.Tag == 17 {
		var result []interface{}
		remaining := value.Bytes
		for len(remaining) != 0 {
			var item asn1.RawValue
			rest, err := asn1.Unmarshal(remaining, &item)
			if err != nil {
				return nil, err
			}
			decoded, err := entitlementValue(item)
			if err != nil {
				return nil, err
			}
			result = append(result, decoded)
			remaining = rest
		}
		return result, nil
	}
	if value.Class != asn1.ClassUniversal {
		return nil, errors.New("unsupported DER entitlement type")
	}
	var target interface{}
	switch value.Tag {
	case asn1.TagNull:
		return nil, nil
	case asn1.TagBoolean:
		target = new(bool)
	case asn1.TagInteger:
		target = new(int64)
	case asn1.TagUTF8String:
		target = new(string)
	case asn1.TagOctetString:
		target = new([]byte)
	case asn1.TagGeneralizedTime:
		target = new(time.Time)
	default:
		return nil, errors.New("unsupported DER entitlement value")
	}
	if _, err := asn1.Unmarshal(value.FullBytes, target); err != nil {
		return nil, err
	}
	switch decoded := target.(type) {
	case *bool:
		return *decoded, nil
	case *int64:
		return *decoded, nil
	case *string:
		return *decoded, nil
	case *[]byte:
		return *decoded, nil
	case *time.Time:
		return *decoded, nil
	}
	return nil, errors.New("unsupported DER entitlement value")
}
