use wide::Data::Sample;
use zidl_cdr::{Binary128, ByteOrder, CdrReader, CdrWriter, XcdrVersion};

fn main() {
    let sample = Sample {
        marker: 0xab,
        array: [
            Binary128::from_bits(0x80000000000000000000000000000000),
            Binary128::from_bits(0x7fff80000123456789abcdef12345678),
        ],
        sequenceValues: vec![Binary128::from_bits(1)],
        ..Sample::default()
    };
    assert_eq!(sample.value.to_bits(), 0x3fff0000000000000000000000000001);
    let mut vectors = include_str!("vectors.txt").lines();
    for version in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        for order in [ByteOrder::Big, ByteOrder::Little] {
            let hex = vectors.next().unwrap();
            let wire: Vec<u8> = (0..hex.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
                .collect();
            let mut storage = [0u8; 84];
            let mut writer = CdrWriter::new_fixed(&mut storage, version, order);
            sample.serialize(&mut writer).unwrap();
            assert_eq!(writer.written(), &wire[4..]);
            let mut reader = CdrReader::from_bytes(&wire).unwrap();
            assert_eq!(Sample::deserialize(&mut reader).unwrap(), sample);
            assert_eq!(reader.remaining(), 0);
        }
    }
}
