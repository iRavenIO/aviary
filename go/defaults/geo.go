package defaults

import (
	"encoding/binary"
	"errors"
	"net/netip"
	"slices"
	"strings"
)

// GeoTable says which country an address belongs to (tools/geo/README.md): sorted start
// addresses with one country index each. A table that is cut short or wrong is refused whole.
type GeoTable struct {
	Label string
	// Codes are the two-letter codes; index 0 is ZZ, "unknown".
	Codes []string

	starts4, starts6 []uint64
	idx4, idx6       []byte
}

var errGeo = errors.New("not a country table, or a damaged one")

// ReadGeoTable reads the format the Swift GeoTable reads.
func ReadGeoTable(data []byte) (*GeoTable, error) {
	ok := true
	take := func(n int) []byte {
		if !ok || n < 0 || n > len(data) {
			ok = false
			return make([]byte, 16)
		}
		out := data[:n]
		data = data[n:]
		return out
	}
	if string(take(4)) != "AVGI" || take(1)[0] != 1 {
		return nil, errGeo
	}
	t := &GeoTable{Label: strings.TrimSpace(string(take(8)))}
	n := int(binary.BigEndian.Uint16(take(2)))
	if !ok || n < 1 || n > 256 {
		return nil, errGeo
	}
	for range n {
		t.Codes = append(t.Codes, string(take(2)))
	}
	n4 := int(binary.BigEndian.Uint32(take(4)))
	n6 := int(binary.BigEndian.Uint32(take(4)))
	if !ok || n4 < 1 || n6 < 1 || n4 > len(data) || n6 > len(data) {
		return nil, errGeo
	}
	starts := func(count, width int) []uint64 {
		raw := take(count * width)
		if !ok {
			return nil
		}
		out := make([]uint64, count)
		for i := range out {
			for _, b := range raw[i*width : (i+1)*width] {
				out[i] = out[i]<<8 | uint64(b)
			}
			// The first start is 0 and the starts strictly ascend.
			if i == 0 && out[i] != 0 || i > 0 && out[i] <= out[i-1] {
				ok = false
			}
		}
		return out
	}
	t.starts4, t.idx4 = starts(n4, 4), take(n4)
	t.starts6, t.idx6 = starts(n6, 8), take(n6)
	if !ok || len(data) != 0 {
		return nil, errGeo
	}
	return t, nil
}

// Known says whether the table has the country code.
func (t *GeoTable) Known(code string) bool {
	return code != "ZZ" && slices.Contains(t.Codes[1:], code)
}

// Country is the code of a public address, or "".
func (t *GeoTable) Country(text string) string {
	addr, err := netip.ParseAddr(text)
	if err != nil || addr.Zone() != "" {
		return ""
	}
	addr = addr.Unmap()
	starts, index, key := t.starts4, t.idx4, uint64(0)
	if addr.Is4() {
		b := addr.As4()
		key = uint64(binary.BigEndian.Uint32(b[:]))
		if special4(uint32(key)) {
			return ""
		}
	} else {
		b := addr.As16()
		// ::/8, unique local, link-local and multicast have no country.
		if b[0] == 0 || b[0]&0xFE == 0xFC || b[0] == 0xFF || b[0] == 0xFE && b[1]&0xC0 == 0x80 {
			return ""
		}
		starts, index, key = t.starts6, t.idx6, binary.BigEndian.Uint64(b[:8])
	}
	i, found := slices.BinarySearch(starts, key)
	if !found {
		i--
	}
	return t.code(index[i])
}

func (t *GeoTable) code(index byte) string {
	if index == 0 || int(index) >= len(t.Codes) {
		return ""
	}
	return t.Codes[index]
}

func special4(a uint32) bool {
	top := a >> 24
	return top == 0 || top == 10 || top == 127 || top >= 224 ||
		top == 100 && a>>22&3 == 1 || top == 169 && a>>16&0xFF == 254 ||
		top == 172 && a>>20&0xF == 1 || top == 192 && a>>16&0xFF == 168 ||
		top == 198 && a>>17&0x7F == 9
}

// GeoRange is a range of addresses of one country, both ends included.
type GeoRange struct {
	First, Last netip.Addr
	Code        string
}

// Ranges are the ranges of the countries, IPv4 first, each family sorted, with neighbouring
// entries of one country joined. An IPv6 range covers whole /64 blocks.
func (t *GeoTable) Ranges(codes []string) []GeoRange {
	var out []GeoRange
	collect := func(starts []uint64, index []byte, addr func(start uint64, last bool) netip.Addr) {
		for i := 0; i < len(starts); i++ {
			code := t.code(index[i])
			if code == "" || !slices.Contains(codes, code) {
				continue
			}
			j := i
			for j+1 < len(starts) && t.code(index[j+1]) == code {
				j++
			}
			// The last address is the one before the next start; after the last start, the
			// highest address.
			end := ^uint64(0)
			if j+1 < len(starts) {
				end = starts[j+1] - 1
			}
			out = append(out, GeoRange{addr(starts[i], false), addr(end, true), code})
			i = j
		}
	}
	collect(t.starts4, t.idx4, func(v uint64, _ bool) netip.Addr {
		var b [4]byte
		binary.BigEndian.PutUint32(b[:], uint32(v))
		return netip.AddrFrom4(b)
	})
	collect(t.starts6, t.idx6, func(v uint64, last bool) netip.Addr {
		var b [16]byte
		binary.BigEndian.PutUint64(b[:8], v)
		if last {
			binary.BigEndian.PutUint64(b[8:], ^uint64(0))
		}
		return netip.AddrFrom16(b)
	})
	return out
}
