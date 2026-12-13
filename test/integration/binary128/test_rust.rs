use wide::Data::{Mutable, Sample};
use zidl_cdr::{Binary128, ByteOrder, CdrError, CdrReader, CdrWriter, XcdrVersion};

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

            let mut short = CdrReader::from_bytes(&wire[..wire.len() - 1]).unwrap();
            assert!(matches!(Sample::deserialize(&mut short), Err(CdrError::Truncated)));

            let mut storage = [0u8; 22];
            let mut writer = CdrWriter::new_fixed(&mut storage, version, order);
            writer.write_u8(0xab).unwrap();
            writer.write_primitive_slice::<Binary128>(&[]).unwrap();
            assert_eq!(
                writer.write_primitive_slice(&sample.array),
                Err(CdrError::Overflow),
            );
            assert_eq!(writer.written(), &[0xab]);

            // The span holds one complete element but truncates the next.
            let array_start = if version == XcdrVersion::Xcdr1 { 28 } else { 24 };
            let mut partial = CdrReader::from_bytes(&wire[..array_start + 31]).unwrap();
            partial.read_u8().unwrap();
            partial.read_f128().unwrap();
            let before = partial.pos();
            assert_eq!(
                partial.read_primitive_array::<Binary128, 2>(),
                Err(CdrError::Truncated),
            );
            assert_eq!(before, partial.pos());
        }
    }
    // Mutable, XCDR2 little-endian: the key member's EMHEADER carries
    // M_FLAG (XTypes 1.3 7.2.2.4.4.4.8), the optional member's does not.
    let hex = vectors.next().unwrap();
    let wire: Vec<u8> = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect();
    let mutable = Mutable {
        keyValue: Binary128::from_bits(0x7fff80000123456789abcdef12345678),
        optionalValue: Some(Binary128::from_bits(0x80000000000000000000000000000000)),
    };
    let mut storage = [0u8; 84];
    let mut writer = CdrWriter::new_fixed(&mut storage, XcdrVersion::Xcdr2, ByteOrder::Little);
    mutable.serialize(&mut writer).unwrap();
    assert_eq!(writer.written(), &wire[4..]);
    let mut reader = CdrReader::from_bytes(&wire).unwrap();
    assert_eq!(Mutable::deserialize(&mut reader).unwrap(), mutable);
}
