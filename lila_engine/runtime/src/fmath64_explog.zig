//! F2 — bit-exact f64 exp/log/pow/hyperbolic kernels (raw bit-pattern API).
//!
//! Only locked IEEE-754 +, -, *, explicit FMA (through ffast.fmaRaw64),
//! comparisons and integer bit work. No std.math, no libm, no host intrinsic.
//! Internal double-double arithmetic gives the polynomials enough headroom for
//! correctly rounded results; every NaN output is canonical 0x7FF8_0000_0000_0000.

const ff = @import("ffast.zig");

const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
const SIGN_BIT: u64 = 0x8000_0000_0000_0000;
const EXP_MASK: u64 = 0x7FF0_0000_0000_0000;
const FRAC_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;
const LN2_HI: f64 = 0x1.62e42fefa39efp-1;
const LN2_LO: f64 = 0x1.abc9e3b39803fp-56;
const INV_LN2_HI: f64 = 0x1.71547652b82fep+0;
const INV_LN2_LO: f64 = 0x1.777d0ffda0d24p-56;
const SQRT2: f64 = 0x1.6a09e667f3bcdp+0;
const MAGIC: f64 = 0x1.0p52;

// ---- F2a: fast table data (128-entry tables, double-double hi/lo) ---------
const LN2_128: DD = .{ .hi = @bitCast(@as(u64, 0x3F762E42FEFA39EF)), .lo = @bitCast(@as(u64, 0x3C0ABC9E3B39803F)) };
const EXP_TABLE = [_]DD{
    .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0163DA9FB3335)), .lo = @bitCast(@as(u64, 0x3C9B61299AB8CDB7)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF02C9A3E778061)), .lo = @bitCast(@as(u64, 0xBC719083535B085D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF04315E86E7F85)), .lo = @bitCast(@as(u64, 0xBC90A31C1977C96E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF059B0D3158574)), .lo = @bitCast(@as(u64, 0x3C8D73E2A475B465)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0706B29DDF6DE)), .lo = @bitCast(@as(u64, 0xBC8C91DFE2B13C27)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0874518759BC8)), .lo = @bitCast(@as(u64, 0x3C6186BE4BB284FF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF09E3ECAC6F383)), .lo = @bitCast(@as(u64, 0x3C91487818316136)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0B5586CF9890F)), .lo = @bitCast(@as(u64, 0x3C98A62E4ADC610B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0CC922B7247F7)), .lo = @bitCast(@as(u64, 0x3C901EDC16E24F71)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0E3EC32D3D1A2)), .lo = @bitCast(@as(u64, 0x3C403A1727C57B53)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0FB66AFFED31B)), .lo = @bitCast(@as(u64, 0xBC6B9BEDC44EBD7B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF11301D0125B51)), .lo = @bitCast(@as(u64, 0xBC96C51039449B3A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF12ABDC06C31CC)), .lo = @bitCast(@as(u64, 0xBC51B514B36CA5C7)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF1429AAEA92DE0)), .lo = @bitCast(@as(u64, 0xBC932FBF9AF1369E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF15A98C8A58E51)), .lo = @bitCast(@as(u64, 0x3C82406AB9EEAB0A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF172B83C7D517B)), .lo = @bitCast(@as(u64, 0xBC819041B9D78A76)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF18AF9388C8DEA)), .lo = @bitCast(@as(u64, 0xBC911023D1970F6C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF1A35BEB6FCB75)), .lo = @bitCast(@as(u64, 0x3C8E5B4C7B4968E4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF1BBE084045CD4)), .lo = @bitCast(@as(u64, 0xBC995386352EF607)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF1D4873168B9AA)), .lo = @bitCast(@as(u64, 0x3C9E016E00A2643C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF1ED5022FCD91D)), .lo = @bitCast(@as(u64, 0xBC91DF98027BB78C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF2063B88628CD6)), .lo = @bitCast(@as(u64, 0x3C8DC775814A8495)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF21F49917DDC96)), .lo = @bitCast(@as(u64, 0x3C82A97E9494A5EE)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF2387A6E756238)), .lo = @bitCast(@as(u64, 0x3C99B07EB6C70573)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF251CE4FB2A63F)), .lo = @bitCast(@as(u64, 0x3C8AC155BEF4F4A4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF26B4565E27CDD)), .lo = @bitCast(@as(u64, 0x3C82BD339940E9D9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF284DFE1F56381)), .lo = @bitCast(@as(u64, 0xBC9A4C3A8C3F0D7E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF29E9DF51FDEE1)), .lo = @bitCast(@as(u64, 0x3C8612E8AFAD1255)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF2B87FD0DAD990)), .lo = @bitCast(@as(u64, 0xBC410ADCD6381AA4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF2D285A6E4030B)), .lo = @bitCast(@as(u64, 0x3C90024754DB41D5)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF2ECAFA93E2F56)), .lo = @bitCast(@as(u64, 0x3C71CA0F45D52383)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF306FE0A31B715)), .lo = @bitCast(@as(u64, 0x3C86F46AD23182E4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF32170FC4CD831)), .lo = @bitCast(@as(u64, 0x3C8A9CE78E18047C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF33C08B26416FF)), .lo = @bitCast(@as(u64, 0x3C932721843659A6)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF356C55F929FF1)), .lo = @bitCast(@as(u64, 0xBC8B5CEE5C4E4628)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF371A7373AA9CB)), .lo = @bitCast(@as(u64, 0xBC963AEABF42EAE2)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF38CAE6D05D866)), .lo = @bitCast(@as(u64, 0xBC9E958D3C9904BD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF3A7DB34E59FF7)), .lo = @bitCast(@as(u64, 0xBC75E436D661F5E3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF3C32DC313A8E5)), .lo = @bitCast(@as(u64, 0xBC9EFFF8375D29C3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF3DEA64C123422)), .lo = @bitCast(@as(u64, 0x3C8ADA0911F09EBC)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF3FA4504AC801C)), .lo = @bitCast(@as(u64, 0xBC97D023F956F9F3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF4160A21F72E2A)), .lo = @bitCast(@as(u64, 0xBC5EF3691C309278)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF431F5D950A897)), .lo = @bitCast(@as(u64, 0xBC81C7DDE35F7999)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF44E086061892D)), .lo = @bitCast(@as(u64, 0x3C489B7A04EF80D0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF46A41ED1D0057)), .lo = @bitCast(@as(u64, 0x3C9C944BD1648A76)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF486A2B5C13CD0)), .lo = @bitCast(@as(u64, 0x3C73C1A3B69062F0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF4A32AF0D7D3DE)), .lo = @bitCast(@as(u64, 0x3C99CB62F3D1BE56)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF4BFDAD5362A27)), .lo = @bitCast(@as(u64, 0x3C7D4397AFEC42E2)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF4DCB299FDDD0D)), .lo = @bitCast(@as(u64, 0x3C98ECDBBC6A7833)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF4F9B2769D2CA7)), .lo = @bitCast(@as(u64, 0xBC94B309D25957E3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF516DAA2CF6642)), .lo = @bitCast(@as(u64, 0xBC8F768569BD93EF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF5342B569D4F82)), .lo = @bitCast(@as(u64, 0xBC807ABE1DB13CAD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF551A4CA5D920F)), .lo = @bitCast(@as(u64, 0xBC8D689CEFEDE59B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF56F4736B527DA)), .lo = @bitCast(@as(u64, 0x3C99BB2C011D93AD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF58D12D497C7FD)), .lo = @bitCast(@as(u64, 0x3C8295E15B9A1DE8)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF5AB07DD485429)), .lo = @bitCast(@as(u64, 0x3C96324C054647AD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF5C9268A5946B7)), .lo = @bitCast(@as(u64, 0x3C3C4B1B816986A2)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF5E76F15AD2148)), .lo = @bitCast(@as(u64, 0x3C9BA6F93080E65E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF605E1B976DC09)), .lo = @bitCast(@as(u64, 0xBC93E2429B56DE47)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6247EB03A5585)), .lo = @bitCast(@as(u64, 0xBC9383C17E40B497)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6434634CCC320)), .lo = @bitCast(@as(u64, 0xBC8C483C759D8933)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6623882552225)), .lo = @bitCast(@as(u64, 0xBC9BB60987591C34)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF68155D44CA973)), .lo = @bitCast(@as(u64, 0x3C6038AE44F73E65)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6A09E667F3BCD)), .lo = @bitCast(@as(u64, 0xBC9BDD3413B26456)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6C012750BDABF)), .lo = @bitCast(@as(u64, 0xBC72895667FF0B0D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6DFB23C651A2F)), .lo = @bitCast(@as(u64, 0xBC6BBE3A683C88AB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF6FF7DF9519484)), .lo = @bitCast(@as(u64, 0xBC883C0F25860EF6)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF71F75E8EC5F74)), .lo = @bitCast(@as(u64, 0xBC816E4786887A99)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF73F9A48A58174)), .lo = @bitCast(@as(u64, 0xBC90A8D96C65D53C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF75FEB564267C9)), .lo = @bitCast(@as(u64, 0xBC90245957316DD3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF780694FDE5D3F)), .lo = @bitCast(@as(u64, 0x3C9866B80A02162D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF7A11473EB0187)), .lo = @bitCast(@as(u64, 0xBC841577EE04992F)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF7C1ED0130C132)), .lo = @bitCast(@as(u64, 0x3C9F124CD1164DD6)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF7E2F336CF4E62)), .lo = @bitCast(@as(u64, 0x3C705D02BA15797E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF80427543E1A12)), .lo = @bitCast(@as(u64, 0xBC927C86626D972B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF82589994CCE13)), .lo = @bitCast(@as(u64, 0xBC9D4C1DD41532D8)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF8471A4623C7AD)), .lo = @bitCast(@as(u64, 0xBC88D684A341CDFB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF868D99B4492ED)), .lo = @bitCast(@as(u64, 0xBC9FC6F89BD4F6BA)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF88AC7D98A6699)), .lo = @bitCast(@as(u64, 0x3C9994C2F37CB53A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF8ACE5422AA0DB)), .lo = @bitCast(@as(u64, 0x3C96E9F156864B27)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF8CF3216B5448C)), .lo = @bitCast(@as(u64, 0xBC70D55E32E9E3AA)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF8F1AE99157736)), .lo = @bitCast(@as(u64, 0x3C85CC13A2E3976C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF9145B0B91FFC6)), .lo = @bitCast(@as(u64, 0xBC9DD6792E582524)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF93737B0CDC5E5)), .lo = @bitCast(@as(u64, 0xBC675FC781B57EBC)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF95A44CBC8520F)), .lo = @bitCast(@as(u64, 0xBC764B7C96A5F039)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF97D829FDE4E50)), .lo = @bitCast(@as(u64, 0xBC9D185B7C1B85D1)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF9A0F170CA07BA)), .lo = @bitCast(@as(u64, 0xBC9173BD91CEE632)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF9C49182A3F090)), .lo = @bitCast(@as(u64, 0x3C7C7C46B071F2BE)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF9E86319E32323)), .lo = @bitCast(@as(u64, 0x3C7824CA78E64C6E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFA0C667B5DE565)), .lo = @bitCast(@as(u64, 0xBC9359495D1CD533)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFA309BEC4A2D33)), .lo = @bitCast(@as(u64, 0x3C96305C7DDC36AB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFA5503B23E255D)), .lo = @bitCast(@as(u64, 0xBC9D2F6EDB8D41E1)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFA799E1330B358)), .lo = @bitCast(@as(u64, 0x3C9BCB7ECAC563C7)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFA9E6B5579FDBF)), .lo = @bitCast(@as(u64, 0x3C90FAC90EF7FD31)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFAC36BBFD3F37A)), .lo = @bitCast(@as(u64, 0xBC8F9234CAE76CD0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFAE89F995AD3AD)), .lo = @bitCast(@as(u64, 0x3C97A1CD345DCC81)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFB0E07298DB666)), .lo = @bitCast(@as(u64, 0xBC9BDEF54C80E425)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFB33A2B84F15FB)), .lo = @bitCast(@as(u64, 0xBC62805E3084D708)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFB59728DE5593A)), .lo = @bitCast(@as(u64, 0xBC9C71DFBBBA6DE3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFB7F76F2FB5E47)), .lo = @bitCast(@as(u64, 0xBC75584F7E54AC3B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFBA5B030A1064A)), .lo = @bitCast(@as(u64, 0xBC9EFCD30E54292E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFBCC1E904BC1D2)), .lo = @bitCast(@as(u64, 0x3C823DD07A2D9E84)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFBF2C25BD71E09)), .lo = @bitCast(@as(u64, 0xBC9EFDCA3F6B9C73)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFC199BDD85529C)), .lo = @bitCast(@as(u64, 0x3C811065895048DD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFC40AB5FFFD07A)), .lo = @bitCast(@as(u64, 0x3C9B4537E083C60A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFC67F12E57D14B)), .lo = @bitCast(@as(u64, 0x3C92884DFF483CAD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFC8F6D9406E7B5)), .lo = @bitCast(@as(u64, 0x3C71ACBC48805C44)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFCB720DCEF9069)), .lo = @bitCast(@as(u64, 0x3C7503CBD1E949DB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFCDF0B555DC3FA)), .lo = @bitCast(@as(u64, 0xBC8DD83B53829D72)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFD072D4A07897C)), .lo = @bitCast(@as(u64, 0xBC9CBC3743797A9C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFD2F87080D89F2)), .lo = @bitCast(@as(u64, 0xBC9D487B719D8578)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFD5818DCFBA487)), .lo = @bitCast(@as(u64, 0x3C82ED02D75B3707)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFD80E316C98398)), .lo = @bitCast(@as(u64, 0xBC911EC18BEDDFE8)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFDA9E603DB3285)), .lo = @bitCast(@as(u64, 0x3C9C2300696DB532)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFDD321F301B460)), .lo = @bitCast(@as(u64, 0x3C92DA5778F018C3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFDFC97337B9B5F)), .lo = @bitCast(@as(u64, 0xBC91A5CD4F184B5C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFE264614F5A129)), .lo = @bitCast(@as(u64, 0xBC97B627817A1496)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFE502EE78B3FF6)), .lo = @bitCast(@as(u64, 0x3C839E8980A9CC8F)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFE7A51FBC74C83)), .lo = @bitCast(@as(u64, 0x3C92D522CA0C8DE2)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFEA4AFA2A490DA)), .lo = @bitCast(@as(u64, 0xBC9E9C23179C2893)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFECF482D8E67F1)), .lo = @bitCast(@as(u64, 0xBC9C93F3B411AD8C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFEFA1BEE615A27)), .lo = @bitCast(@as(u64, 0x3C9DC7F486A4B6B0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFF252B376BBA97)), .lo = @bitCast(@as(u64, 0x3C93A1A5BF0D8E43)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFF50765B6E4540)), .lo = @bitCast(@as(u64, 0x3C99D3E12DD8A18B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFF7BFDAD9CBE14)), .lo = @bitCast(@as(u64, 0xBC9DBB12D006350A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFFA7C1819E90D8)), .lo = @bitCast(@as(u64, 0x3C874853F3A5931E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FFFD3C22B8F71F1)), .lo = @bitCast(@as(u64, 0x3C62EB74966579E7)) },
};
const INV_FACT = [_]DD{
    .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) },
    .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC5555555555555)), .lo = @bitCast(@as(u64, 0x3C65555555555555)) },
    .{ .hi = @bitCast(@as(u64, 0x3FA5555555555555)), .lo = @bitCast(@as(u64, 0x3C45555555555555)) },
    .{ .hi = @bitCast(@as(u64, 0x3F81111111111111)), .lo = @bitCast(@as(u64, 0x3C01111111111111)) },
    .{ .hi = @bitCast(@as(u64, 0x3F56C16C16C16C17)), .lo = @bitCast(@as(u64, 0xBBEF49F49F49F49F)) },
    .{ .hi = @bitCast(@as(u64, 0x3F2A01A01A01A01A)), .lo = @bitCast(@as(u64, 0x3B6A01A01A01A01A)) },
    .{ .hi = @bitCast(@as(u64, 0x3EFA01A01A01A01A)), .lo = @bitCast(@as(u64, 0x3B3A01A01A01A01A)) },
    .{ .hi = @bitCast(@as(u64, 0x3EC71DE3A556C734)), .lo = @bitCast(@as(u64, 0xBB6C154F8DDC6C00)) },
};
const LOG_TABLE = [_]DD{
    .{ .hi = @bitCast(@as(u64, 0x0000000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) },
    .{ .hi = @bitCast(@as(u64, 0x3F7FE02A6B106789)), .lo = @bitCast(@as(u64, 0xBBCE44B7E3711EBF)) },
    .{ .hi = @bitCast(@as(u64, 0x3F8FC0A8B0FC03E4)), .lo = @bitCast(@as(u64, 0xBC183092C59642A1)) },
    .{ .hi = @bitCast(@as(u64, 0x3F97B91B07D5B11B)), .lo = @bitCast(@as(u64, 0xBC35B602ACE3A510)) },
    .{ .hi = @bitCast(@as(u64, 0x3F9F829B0E783300)), .lo = @bitCast(@as(u64, 0x3C333E3F04F1EF23)) },
    .{ .hi = @bitCast(@as(u64, 0x3FA39E87B9FEBD60)), .lo = @bitCast(@as(u64, 0xBC45BFA937F551BB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FA77458F632DCFC)), .lo = @bitCast(@as(u64, 0x3C418D3CA87B9296)) },
    .{ .hi = @bitCast(@as(u64, 0x3FAB42DD711971BF)), .lo = @bitCast(@as(u64, 0xBC3EB9759C130499)) },
    .{ .hi = @bitCast(@as(u64, 0x3FAF0A30C01162A6)), .lo = @bitCast(@as(u64, 0x3C485F325C5BBACD)) },
    .{ .hi = @bitCast(@as(u64, 0x3FB16536EEA37AE1)), .lo = @bitCast(@as(u64, 0xBC379DA3E8C22CDA)) },
    .{ .hi = @bitCast(@as(u64, 0x3FB341D7961BD1D1)), .lo = @bitCast(@as(u64, 0xBC5B599F227BECBB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FB51B073F06183F)), .lo = @bitCast(@as(u64, 0x3C5A49E39A1A8BE4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FB6F0D28AE56B4C)), .lo = @bitCast(@as(u64, 0xBC5906D99184B992)) },
    .{ .hi = @bitCast(@as(u64, 0x3FB8C345D6319B21)), .lo = @bitCast(@as(u64, 0xBC24A697AB3424A9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FBA926D3A4AD563)), .lo = @bitCast(@as(u64, 0x3C5942F48AA70EA9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FBC5E548F5BC743)), .lo = @bitCast(@as(u64, 0x3C35D617EF8161B1)) },
    .{ .hi = @bitCast(@as(u64, 0x3FBE27076E2AF2E6)), .lo = @bitCast(@as(u64, 0xBC361578001E0162)) },
    .{ .hi = @bitCast(@as(u64, 0x3FBFEC9131DBEABB)), .lo = @bitCast(@as(u64, 0xBC55746B9981B36C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC0D77E7CD08E59)), .lo = @bitCast(@as(u64, 0x3C69A5DC5E9030AC)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC1B72AD52F67A0)), .lo = @bitCast(@as(u64, 0x3C5483023472CD74)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC29552F81FF523)), .lo = @bitCast(@as(u64, 0x3C6301771C407DBF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC371FC201E8F74)), .lo = @bitCast(@as(u64, 0x3C5DE6CB62AF18A0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC44D2B6CCB7D1E)), .lo = @bitCast(@as(u64, 0x3C69F4F6543E1F88)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC526E5E3A1B438)), .lo = @bitCast(@as(u64, 0xBC6746FF8A470D3A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC5FF3070A793D4)), .lo = @bitCast(@as(u64, 0xBC5BC60EFAFC6F6E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC6D60FE719D21D)), .lo = @bitCast(@as(u64, 0xBC6CAAE268ECD179)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC7AB890210D909)), .lo = @bitCast(@as(u64, 0x3C4BE36B2D6A0608)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC87FA06520C911)), .lo = @bitCast(@as(u64, 0xBC6BF7FDBFA08D9A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FC9525A9CF456B4)), .lo = @bitCast(@as(u64, 0x3C6D904C1D4E2E26)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCA23BC1FE2B563)), .lo = @bitCast(@as(u64, 0x3C493711B07A998C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCAF3C94E80BFF3)), .lo = @bitCast(@as(u64, 0xBC5398CFF3641985)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCBC286742D8CD6)), .lo = @bitCast(@as(u64, 0x3C54FCE744870F55)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCC8FF7C79A9A22)), .lo = @bitCast(@as(u64, 0xBC64F689F8434012)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCD5C216B4FBB91)), .lo = @bitCast(@as(u64, 0x3C66E443597E4D40)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCE27076E2AF2E6)), .lo = @bitCast(@as(u64, 0xBC461578001E0162)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCEF0ADCBDC5936)), .lo = @bitCast(@as(u64, 0x3C648637950DC20D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FCFB9186D5E3E2B)), .lo = @bitCast(@as(u64, 0xBC6CAAAE64F21ACB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD0402594B4D041)), .lo = @bitCast(@as(u64, 0xBC628EC217A5022D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD0A324E27390E3)), .lo = @bitCast(@as(u64, 0x3C77DCFDE8061C03)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD1058BF9AE4AD5)), .lo = @bitCast(@as(u64, 0x3C589FA0AB4CB31D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD1675CABABA60E)), .lo = @bitCast(@as(u64, 0x3C2CE63EAB883717)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD1C898C16999FB)), .lo = @bitCast(@as(u64, 0xBC30E5C62AFF1C44)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD22941FBCF7966)), .lo = @bitCast(@as(u64, 0xBC776F5EB09628AF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD2895A13DE86A3)), .lo = @bitCast(@as(u64, 0x3C77AD24C13F040E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD2E8E2BAE11D31)), .lo = @bitCast(@as(u64, 0xBC78F4CDB95EBDF9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD347DD9A987D55)), .lo = @bitCast(@as(u64, 0xBC64DD4C580919F8)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD3A64C556945EA)), .lo = @bitCast(@as(u64, 0xBC6C68651945F97C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD404308686A7E4)), .lo = @bitCast(@as(u64, 0xBC70BCFB6082CE6D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD4618BC21C5EC2)), .lo = @bitCast(@as(u64, 0x3C7F42DECDECCF1D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD4BE5F957778A1)), .lo = @bitCast(@as(u64, 0xBC6259B35B04813D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD51AAD872DF82D)), .lo = @bitCast(@as(u64, 0x3C43927AC19F55E3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD5767717455A6C)), .lo = @bitCast(@as(u64, 0x3C7526ADB283660C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD5D1BDBF5809CA)), .lo = @bitCast(@as(u64, 0x3C74236383DC7FE1)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD62C82F2B9C795)), .lo = @bitCast(@as(u64, 0x3C67B7AF915300E5)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD686C81E9B14AF)), .lo = @bitCast(@as(u64, 0xBC6DDEA0F7F58E3D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD6E08EAA2BA1E4)), .lo = @bitCast(@as(u64, 0xBC7CFB1B39CA3A0F)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD739D7F6BBD007)), .lo = @bitCast(@as(u64, 0xBC78C76CEB014B04)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD792A55FDD47A2)), .lo = @bitCast(@as(u64, 0x3C7F057691FE9ED7)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD7EAF83B82AFC3)), .lo = @bitCast(@as(u64, 0x3C792CE979ED2950)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD842D1DA1E8B17)), .lo = @bitCast(@as(u64, 0x3C724EC519784676)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD89A3386C1425B)), .lo = @bitCast(@as(u64, 0xBC729639DFBBF0FB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD8F11E873662C7)), .lo = @bitCast(@as(u64, 0x3C7F85DA755A61A3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD947941C2116FB)), .lo = @bitCast(@as(u64, 0xBC716CC8BAE0BBE4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD99D958117E08B)), .lo = @bitCast(@as(u64, 0xBC6A2B6889DC3E72)) },
    .{ .hi = @bitCast(@as(u64, 0x3FD9F323ECBF984C)), .lo = @bitCast(@as(u64, 0xBC4A92E513217F5C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDA484090E5BB0A)), .lo = @bitCast(@as(u64, 0x3C65FE535B875A75)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDA9CEC9A9A084A)), .lo = @bitCast(@as(u64, 0xBC7CADEC02B436AF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDAF1293247786B)), .lo = @bitCast(@as(u64, 0x3C5133844A15DC28)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDB44F77BCC8F63)), .lo = @bitCast(@as(u64, 0xBC7CD04495459C78)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDB9858969310FB)), .lo = @bitCast(@as(u64, 0x3C7663EC53E23BC4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDBEB4D9DA71B7C)), .lo = @bitCast(@as(u64, 0xBC40F3C590A887CA)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDC3DD7A7CDAD4D)), .lo = @bitCast(@as(u64, 0x3C7CECF052DEA69B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDC8FF7C79A9A22)), .lo = @bitCast(@as(u64, 0xBC74F689F8434012)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDCE1AF0B85F3EB)), .lo = @bitCast(@as(u64, 0x3C7EDF4AF2AB4267)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDD32FE7E00EBD5)), .lo = @bitCast(@as(u64, 0x3C7877B232FAFA37)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDD83E7258A2F3E)), .lo = @bitCast(@as(u64, 0x3C741456E8BB2511)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDDD46A04C1C4A1)), .lo = @bitCast(@as(u64, 0xBC70467656D8B892)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDE24881A7C6C26)), .lo = @bitCast(@as(u64, 0x3C5CBD8F45954A46)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDE744261D68788)), .lo = @bitCast(@as(u64, 0xBC5C825C90C344B9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDEC399D2468CC0)), .lo = @bitCast(@as(u64, 0x3C575CEE53F35397)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDF128F5FAF06ED)), .lo = @bitCast(@as(u64, 0xBC7328DF13BB38C3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDF6123FA7028AC)), .lo = @bitCast(@as(u64, 0x3C78515B0F2DB341)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDFAF588F78F31F)), .lo = @bitCast(@as(u64, 0xBC6328260D8ABCA0)) },
    .{ .hi = @bitCast(@as(u64, 0x3FDFFD2E0857F498)), .lo = @bitCast(@as(u64, 0x3C7565F40D9321AF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE02552A5A5D0FF)), .lo = @bitCast(@as(u64, 0xBC7CB1CB51408C00)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE04BDF9DA926D2)), .lo = @bitCast(@as(u64, 0x3C897F304022C9DF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE0723E5C1CDF40)), .lo = @bitCast(@as(u64, 0x3C8395E58E2445BB)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE0986F4F573521)), .lo = @bitCast(@as(u64, 0xBC81B8095AC02F01)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE0BE72E4252A83)), .lo = @bitCast(@as(u64, 0xBC8259DA11330801)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE0E44985D1CC8C)), .lo = @bitCast(@as(u64, 0xBC522A3442D2D384)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE109F39E2D4C97)), .lo = @bitCast(@as(u64, 0xBC30E09B27A4373A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE12F719593EFBC)), .lo = @bitCast(@as(u64, 0x3C84C048C671F435)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE154C3D2F4D5EA)), .lo = @bitCast(@as(u64, 0xBC859C33171A6876)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE179EABBD899A1)), .lo = @bitCast(@as(u64, 0xBC800E7C6417E0B4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE19EE6B467C96F)), .lo = @bitCast(@as(u64, 0xBC79D1A11443F10C)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE1C3B81F713C25)), .lo = @bitCast(@as(u64, 0xBC80DAC1C4C810E9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE1E85F5E7040D0)), .lo = @bitCast(@as(u64, 0x3C7EF62CD2F9F1E3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE20CDCD192AB6E)), .lo = @bitCast(@as(u64, 0xBC8B2BF0BC229014)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE23130D7BEBF43)), .lo = @bitCast(@as(u64, 0xBC8F48725E374D6E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE2555BCE98F7CB)), .lo = @bitCast(@as(u64, 0x3C7E021D6D6881E7)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE2795E1289B11B)), .lo = @bitCast(@as(u64, 0xBC6487C0C246978E)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE29D37FEC2B08B)), .lo = @bitCast(@as(u64, 0xBC7BD1949A2D1982)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE2C0E9ED448E8C)), .lo = @bitCast(@as(u64, 0xBC81A158F3917586)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE2E47436E40268)), .lo = @bitCast(@as(u64, 0x3C80150861A4886B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE307D7334F10BE)), .lo = @bitCast(@as(u64, 0x3C6FB590A1F566DA)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE32B1339121D71)), .lo = @bitCast(@as(u64, 0x3C7902AB5B3D916B)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE34E289D9CE1D3)), .lo = @bitCast(@as(u64, 0x3C66EB92D885CE4F)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE37117B54747B6)), .lo = @bitCast(@as(u64, 0xBC7D117EDBDD9103)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE393E0D3562A1A)), .lo = @bitCast(@as(u64, 0xBC858EEF67F2483A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE3B68449FFFC23)), .lo = @bitCast(@as(u64, 0xBC841C484F9E9B26)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE3D9026A7156FB)), .lo = @bitCast(@as(u64, 0xBC86FEF670BD4B62)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE3FB5B84D16F42)), .lo = @bitCast(@as(u64, 0x3C86D3A754172AEF)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE41D8FE84672AE)), .lo = @bitCast(@as(u64, 0x3C89192F30BD1806)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE43F9FE2F9CE67)), .lo = @bitCast(@as(u64, 0x3C8E9C9EE6D83B86)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE4618BC21C5EC2)), .lo = @bitCast(@as(u64, 0x3C8F42DECDECCF1D)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE48353D1EA88DF)), .lo = @bitCast(@as(u64, 0x3C8CF57A2ECC07F4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE4A4F85DB03EBB)), .lo = @bitCast(@as(u64, 0x3C313DFA3D3761B6)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE4C679AFCCEE3A)), .lo = @bitCast(@as(u64, 0xBC83A5C4C8B39E41)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE4E7D811B75BB1)), .lo = @bitCast(@as(u64, 0xBC88D3D9EA6E9EA9)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE50913CC01686B)), .lo = @bitCast(@as(u64, 0x3C82F2CE96C2D5B1)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE52A2D265BC5AB)), .lo = @bitCast(@as(u64, 0xBC61883750EA4D0A)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE54B2467999498)), .lo = @bitCast(@as(u64, 0xBC85BAAF5D2F09F4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE56BF9D5B3F399)), .lo = @bitCast(@as(u64, 0x3C80471885CD8FF3)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE58CADB5CD7989)), .lo = @bitCast(@as(u64, 0x3C7849792EC98458)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE5AD404C359F2D)), .lo = @bitCast(@as(u64, 0xBC435955683F7196)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE5CDB1DC6C1765)), .lo = @bitCast(@as(u64, 0xBC8CC2470E8A3DF4)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE5EE02A9241675)), .lo = @bitCast(@as(u64, 0x3C8C358257F49082)) },
    .{ .hi = @bitCast(@as(u64, 0x3FE60E32F44788D9)), .lo = @bitCast(@as(u64, 0xBC7AC1BB52FA589B)) },
};
const LOG_C3_HI: f64 = @bitCast(@as(u64, 0x3FD5555555555555));
const LOG_C5_HI: f64 = @bitCast(@as(u64, 0x3FC999999999999A));
const LOG_C7_HI: f64 = @bitCast(@as(u64, 0x3FC2492492492492));
const INV_LN2_128: f64 = INV_LN2_HI * 128.0;

inline fn fromBits(b: u64) f64 {
    return @bitCast(b);
}
inline fn toBits(x: f64) u64 {
    return @bitCast(x);
}
inline fn negF(x: f64) f64 {
    return -x;
}
inline fn absF(x: f64) f64 {
    return fromBits(toBits(x) & 0x7FFF_FFFF_FFFF_FFFF);
}
inline fn isNanF(x: f64) bool {
    return x != x;
}
inline fn signOfBits(b: u64) bool {
    return (b & SIGN_BIT) != 0;
}
inline fn isInfBits(b: u64) bool {
    return (b & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK;
}
inline fn isZeroBits(b: u64) bool {
    return (b & 0x7FFF_FFFF_FFFF_FFFF) == 0;
}
inline fn canonFromBits(b: u64) u64 {
    const ab = b & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    return b;
}
inline fn canonValue(x: f64) u64 {
    if (x != x) return CANON_NAN;
    return toBits(x);
}
inline fn fma(a: f64, b: f64, c: f64) f64 {
    return ff.fmaRaw64(a, b, c);
}

const DD = struct { hi: f64, lo: f64 };

inline fn dd(x: f64) DD {
    return .{ .hi = x, .lo = 0.0 };
}
inline fn twoSum(a: f64, b: f64) DD {
    const s = a + b;
    const bb = s - a;
    const err = (a - (s - bb)) + (b - bb);
    return .{ .hi = s, .lo = err };
}
inline fn quickTwoSum(a: f64, b: f64) DD {
    const s = a + b;
    const err = b - (s - a);
    return .{ .hi = s, .lo = err };
}
inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = fma(a, b, -p);
    return .{ .hi = p, .lo = e };
}
inline fn ddAdd(a: DD, b: DD) DD {
    var s = twoSum(a.hi, b.hi);
    const t = twoSum(a.lo, b.lo);
    s.lo += t.hi;
    s = quickTwoSum(s.hi, s.lo);
    s.lo += t.lo;
    return quickTwoSum(s.hi, s.lo);
}
inline fn ddSub(a: DD, b: DD) DD {
    return ddAdd(a, .{ .hi = -b.hi, .lo = -b.lo });
}
inline fn ddMul(a: DD, b: DD) DD {
    const p = twoProd(a.hi, b.hi);
    const e = p.lo + (a.hi * b.lo + a.lo * b.hi);
    return quickTwoSum(p.hi, e);
}
inline fn ddMulF(a: DD, b: f64) DD {
    const p = twoProd(a.hi, b);
    const e = p.lo + a.lo * b;
    return quickTwoSum(p.hi, e);
}
inline fn ddSqr(a: DD) DD {
    const p = twoProd(a.hi, a.hi);
    const e = p.lo + (2.0 * a.hi * a.lo + a.lo * a.lo);
    return quickTwoSum(p.hi, e);
}
inline fn ddDivF(a: DD, b: f64) DD {
    const q1 = a.hi / b;
    const p = twoProd(q1, b);
    const r = ddSub(a, p);
    const q2 = (r.hi + r.lo) / b;
    return quickTwoSum(q1, q2);
}
inline fn ddDiv(a: DD, b: DD) DD {
    const q1 = a.hi / b.hi;
    var r = ddSub(a, ddMulF(b, q1));
    const q2 = r.hi / b.hi;
    r = ddSub(r, ddMulF(b, q2));
    const q3 = r.hi / b.hi;
    const s = quickTwoSum(q1, q2);
    return ddAdd(s, dd(q3));
}
inline fn ddToF64(a: DD) f64 {
    return a.hi + a.lo;
}

// Round v (|v| <= ~2^51) to the nearest integer f64 (ties to even), using
// only + and -: the classic 2^52 trick.
inline fn roundEvenF64(v: f64) f64 {
    const av = absF(v);
    if (av >= MAGIC) return v;
    // Work on |v|: v + 2^52 is >= 2^52 and has spacing 1, so the classic
    // trick is exact for both signs (v + 2^52 for v < 0 would fall below
    // 2^52 where the spacing is 0.5 and produce a half-integer).
    const t = (av + MAGIC) - MAGIC;
    return if (v < 0.0) -t else t;
}
inline fn roundEvenI64(v: f64) i64 {
    return @intFromFloat(roundEvenF64(v));
}

inline fn pow2Bits(e: i32) u64 {
    // e in [-1022, 1023]
    return @as(u64, @intCast(e + 1023)) << 52;
}

/// Exact multiplication by a power of two whenever the result is a normal
/// binary64 (and the correctly rounded result otherwise).
fn scalbnF64(x: f64, n: i32) f64 {
    if (x == 0.0 or isNanF(x) or (toBits(x) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) return x;
    var y = x;
    var k = n;
    while (k > 1023) {
        y *= fromBits(pow2Bits(1023));
        k -= 1023;
        if ((toBits(y) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) return y;
    }
    while (k < -1022) {
        y *= fromBits(pow2Bits(-1022));
        k += 1022;
    }
    if (k >= -1022 and k <= 1023) {
        y *= fromBits(pow2Bits(k));
    }
    return y;
}

/// Scale a DD by 2^k; both parts are shifted with normal scaling when the
/// result is normal. Used only where the caller knows the result is normal.
fn scaleDDNormal(a: DD, k: i32) DD {
    const hi = scalbnF64(a.hi, k);
    var lo: f64 = 0.0;
    // lo is tiny; if its scaling underflows, its contribution is far below
    // the final rounding boundary of a normal result.
    if (a.lo != 0.0) {
        const lb = toBits(a.lo);
        const le: i32 = @as(i32, @intCast((lb >> 52) & 0x7FF)) - 1023 + k;
        if (le > -1022) lo = scalbnF64(a.lo, k) else if (le >= -1074) lo = scalbnF64(a.lo, k);
    }
    return .{ .hi = hi, .lo = lo };
}

/// Round a DD value d * 2^k (d.hi in [0.5, 2.5], d positive) to binary64
/// bits, handling normal, subnormal, overflow and underflow boundaries.
fn scaleRound(d: DD, k: i32) u64 {
    if (d.hi == 0.0 and d.lo == 0.0) return 0;
    // approximate binary exponent of d
    const db = toBits(d.hi);
    const de: i32 = @as(i32, @intCast((db >> 52) & 0x7FF)) - 1023;
    const res_e = de + k;
    // Subnormal / zero range.
    if (res_e <= -1023) {
        const n = k + 1074;
        if (n < 0) {
            // n == -1 means the value is d/2 * 2^-1074 with d in [0.5,2]:
            // it rounds to 1 only when strictly above the 0.5 tie.
            if (n == -1) {
                const half = d.hi * 0.5 + d.lo * 0.5;
                return if (half > 0.5) 1 else 0;
            }
            return 0;
        }
        // scaled = d * 2^n is in [0, 2^52) and normal; round to nearest int.
        const scaled_hi = scalbnF64(d.hi, n);
        var scaled_lo: f64 = 0.0;
        // lo scaled via normal scaling where possible
        if (d.lo != 0.0) {
            const lb = toBits(d.lo);
            const le: i32 = @as(i32, @intCast((lb >> 52) & 0x7FF)) - 1023 + n;
            if (le > -1022) scaled_lo = scalbnF64(d.lo, n) else if (le >= -1074) scaled_lo = scalbnF64(d.lo, n);
        }
        // Round the DD sum to an integer multiple of 2^-1074.
        const s = scaled_hi + MAGIC;
        const t = s - MAGIC;
        const rem = (scaled_hi - t) + scaled_lo;
        var n_int_bits: u64 = toBits(s) & FRAC_MASK;
        // s is 2^52 + N; the low mantissa bits are N.
        if (rem > 0.5) {
            n_int_bits += 1;
        } else if (rem < -0.5) {
            n_int_bits -= 1;
        } else if (rem == 0.5 or rem == -0.5) {
            if ((n_int_bits & 1) != 0) {
                if (rem > 0.0) n_int_bits += 1 else n_int_bits -= 1;
            }
        }
        return n_int_bits; // subnormal representation: N * 2^-1074
    }
    // Normal and overflow ranges: round the DD to the nearest f64 first
    // (dd.hi + dd.lo, hardware RNE), then multiply by the exact power of two.
    // Scaling before rounding loses dd.lo when dd.lo * 2^k underflows even
    // though the result is normal (that was a 0.549-ulp rounding error near
    // the min normal boundary). exact scaling of a rounded f64 preserves the
    // 0.5-ulp rounding bond.
    const v = ddToF64(d);
    const vb = toBits(v);
    const ve: i32 = @as(i32, @intCast((vb >> 52) & 0x7FF));
    const ne = ve + k;
    if (ne >= 1 and ne <= 2046) {
        const rb = (vb & ~(@as(u64, 0x7FF) << 52)) | (@as(u64, @intCast(ne)) << 52);
        return canonValue(fromBits(rb));
    }
    return canonValue(scalbnF64(v, k));
}

// ---------------------------------------------------------------------------
// exp

inline fn expPolyFast(r: DD) DD {
    // exp(r), |r| <= ln2/256: Estrin in r^2, coefficients 1/n! (n=0..6).
    const s = ddMul(r, r);
    const u = ddAdd(INV_FACT[0], r); // 1 + r
    const v = ddAdd(INV_FACT[2], ddMulF(r, INV_FACT[3].hi)); // 1/2 + r/6
    const w = ddAdd(INV_FACT[4], ddMulF(r, INV_FACT[5].hi)); // 1/24 + r/120
    const q = ddAdd(w, ddMulF(s, INV_FACT[6].hi)); // + r^2/720
    const inner = ddAdd(v, ddMul(s, q));
    return ddAdd(u, ddMul(s, inner));
}

/// exp(x) as d * 2^k; fast table path (table 2^(j/64) + degree-9 Taylor).
const ExpSplit = struct { d: DD, k: i32 };

inline fn expSplit(x: f64) ExpSplit {
    return expSplitDD(dd(x));
}

inline fn expSplitDD(v: DD) ExpSplit {
    const kf = roundEvenF64(v.hi * INV_LN2_128);
    const n: i64 = roundEvenI64(kf);
    const q: i32 = @intCast(@divFloor(n, 128));
    const j: usize = @intCast(@mod(n, 128));
    const r = ddSub(v, ddMulF(LN2_128, kf));
    const e = expPolyFast(r);
    const d = ddMul(e, EXP_TABLE[j]);
    return .{ .d = d, .k = q };
}

pub fn expF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) 0 else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000; // +0/-0 -> 1
    const x = fromBits(a);
    // Conservative early gates; scaleRound does the exact boundary rounding
    // (including the half-min-subnormal tie and the maxfinite/inf boundary).
    if (x > 709.79) return 0x7FF0_0000_0000_0000;
    if (x < -746.0) return 0;
    const sp = expSplit(x);
    return scaleRound(sp.d, sp.k);
}

pub fn exp2F64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) 0 else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000;
    const x = fromBits(a);
    if (x >= 1024.0) return 0x7FF0_0000_0000_0000;
    if (x <= -1075.0) return 0;
    const nf = roundEvenF64(x * 128.0);
    const n: i64 = roundEvenI64(nf);
    const q: i32 = @intCast(@divFloor(n, 128));
    const j: usize = @intCast(@mod(n, 128));
    const r = x - nf / 128.0; // exact (Sterbenz / power-of-two grid)
    const rr = ddMulF(.{ .hi = LN2_HI, .lo = LN2_LO }, r);
    const e = expPolyFast(rr);
    const d = ddMul(e, EXP_TABLE[j]);
    return scaleRound(d, q);
}

// ---------------------------------------------------------------------------
// log / log2

inline fn logReduced(ab: u64) struct { e: i32, m: f64 } {
    // ab is positive finite, nonzero; m in [1, 2).
    const ebits: u32 = @intCast((ab >> 52) & 0x7FF);
    if (ebits == 0) {
        const xs = fromBits(ab) * 0x1.0p54;
        const b = toBits(xs);
        return .{
            .e = @as(i32, @intCast((b >> 52) & 0x7FF)) - 1023 - 54,
            .m = fromBits((b & FRAC_MASK) | (0x3FF << 52)),
        };
    }
    return .{
        .e = @as(i32, @intCast(ebits)) - 1023,
        .m = fromBits((ab & FRAC_MASK) | (0x3FF << 52)),
    };
}

/// log(m) for m in [1,2) as DD: 128-entry table + degree-7 atanh series.
inline fn logM(m: f64) DD {
    const j: usize = @intFromFloat((m - 1.0) * 128.0);
    const m0: f64 = 1.0 + @as(f64, @floatFromInt(j)) * 0.0078125;
    const u = m - m0; // exact by Sterbenz
    const ds = twoSum(m, m0);
    const den = ds.hi;
    const fhi = u / den;
    var rem = fma(-fhi, den, u);
    rem = fma(-fhi, ds.lo, rem);
    const flo = rem / den;
    const f = quickTwoSum(fhi, flo);
    const s = ddMul(f, f);
    const s2 = ddMul(s, s);
    const uu = ddAdd(DD{ .hi = 1.0, .lo = 0.0 }, ddMulF(s, LOG_C3_HI));
    const qq = ddAdd(DD{ .hi = LOG_C5_HI, .lo = 0.0 }, ddMulF(s, LOG_C7_HI));
    const pp = ddAdd(uu, ddMul(s2, qq));
    var sum = ddMul(f, pp);
    sum = ddAdd(sum, sum);
    return ddAdd(LOG_TABLE[j], sum);
}

inline fn logDD(ab: u64) DD {
    const rd = logReduced(ab);
    const lm = logM(rd.m);
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const el = ddMulF(ln2, @as(f64, @floatFromInt(rd.e)));
    return ddAdd(lm, el);
}

pub fn logF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) CANON_NAN else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0xFFF0_0000_0000_0000; // -inf
    if (signOfBits(a)) return CANON_NAN;
    if (ab == 0x3FF0_0000_0000_0000) return 0;
    const l = logDD(ab);
    return canonValue(ddToF64(l));
}

pub fn log2F64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) CANON_NAN else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0xFFF0_0000_0000_0000;
    if (signOfBits(a)) return CANON_NAN;
    if (ab == 0x3FF0_0000_0000_0000) return 0;
    // Exact powers of two (including subnormals) have an exact integer log2.
    if ((ab & FRAC_MASK) == 0) {
        const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
        return canonValue(@as(f64, @floatFromInt(e)));
    }
    const l = logDD(ab);
    const inv = DD{ .hi = INV_LN2_HI, .lo = INV_LN2_LO };
    const q = ddMul(l, inv);
    return canonValue(ddToF64(q));
}

// ---------------------------------------------------------------------------
// pow

inline fn isIntegerBits(a: u64) bool {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
    if (e < 0) return false;
    if (e >= 52) return true;
    const frac_bits: u6 = @intCast(52 - e);
    const mask = (@as(u64, 1) << frac_bits) - 1;
    return (ab & mask) == 0;
}
inline fn isOddIntegerBits(a: u64) bool {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
    if (e < 0) return false;
    if (e >= 53) return false; // |y| >= 2^53 is even (spacing >= 2)
    const shift: u6 = @intCast(52 - e);
    return ((ab >> shift) & 1) != 0;
}

inline fn expFromDD(z: DD) u64 {
    if (z.hi > 709.79) return 0x7FF0_0000_0000_0000;
    if (z.hi < -746.0) return 0;
    const sp = expSplitDD(z);
    return scaleRound(sp.d, sp.k);
}

pub fn powF64(xb: u64, yb: u64) u64 {
    const y = fromBits(yb);
    const axb = xb & 0x7FFF_FFFF_FFFF_FFFF;
    const ayb = yb & 0x7FFF_FFFF_FFFF_FFFF;
    // y == 0 -> 1 for every x (including NaN)
    if (ayb == 0) return 0x3FF0_0000_0000_0000;
    if (xb == 0x3FF0_0000_0000_0000) return 0x3FF0_0000_0000_0000; // +1^y = 1
    if (ayb > EXP_MASK) return CANON_NAN;
    if (axb > EXP_MASK) return CANON_NAN; // NaN base (y != 0)
    const xneg = signOfBits(xb);
    const yneg = signOfBits(yb);
    const y_abs_inf = ayb == EXP_MASK;
    const x_abs_inf = axb == EXP_MASK;
    if (y_abs_inf) {
        if (axb == 0x3FF0_0000_0000_0000) return 0x3FF0_0000_0000_0000; // (-1)^+-inf = 1
        const ax_gt1 = axb > 0x3FF0_0000_0000_0000;
        if (ax_gt1) return if (yneg) 0 else 0x7FF0_0000_0000_0000;
        return if (yneg) 0x7FF0_0000_0000_0000 else 0;
    }
    if (x_abs_inf) {
        if (!xneg) return if (yneg) 0 else 0x7FF0_0000_0000_0000;
        // (-inf)^y
        if (isIntegerBits(yb)) {
            const odd = isOddIntegerBits(yb);
            if (yneg) return if (odd) SIGN_BIT else 0;
            return if (odd) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
        }
        return if (yneg) 0 else 0x7FF0_0000_0000_0000;
    }
    if (axb == 0) {
        // zero base
        const odd = isIntegerBits(yb) and isOddIntegerBits(yb);
        const neg_res = xneg and odd;
        if (yneg) {
            if (neg_res) return 0xFFF0_0000_0000_0000;
            return 0x7FF0_0000_0000_0000;
        }
        if (neg_res) return SIGN_BIT;
        return 0;
    }
    var neg_res = false;
    if (xneg) {
        if (!isIntegerBits(yb)) return CANON_NAN;
        neg_res = isOddIntegerBits(yb);
    }
    const l = logDD(axb);
    // A huge exponent can overflow the f64 product before the DD multiply;
    // decide the direction from the sign of log(|x|) * y instead.
    const approx = l.hi * y;
    if (isNanF(approx) or (toBits(approx) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) {
        const prod_neg = ((toBits(l.hi) ^ toBits(y)) & SIGN_BIT) != 0;
        if (prod_neg) return if (neg_res) SIGN_BIT else 0;
        return if (neg_res) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    }
    const z = ddMulF(l, y);
    // Overflow / underflow short cuts before the DD reduction.
    if (z.hi > 709.79) return if (neg_res) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    if (z.hi < -746.0) return if (neg_res) SIGN_BIT else 0;
    var rb = expFromDD(z);
    if (neg_res) rb |= SIGN_BIT;
    return rb;
}

// ---------------------------------------------------------------------------
// sinh / cosh / tanh

/// exp(v) as a DD value (normal range) for hyperbolics. Takes a DD argument
/// so the low part of x - ln2 is not lost for large x.
inline fn expDDNormal(v: DD) DD {
    const sp = expSplitDD(v);
    const hi = scalbnF64(sp.d.hi, sp.k);
    const lo = if (sp.d.lo != 0.0) scalbnF64(sp.d.lo, sp.k) else 0.0;
    return .{ .hi = hi, .lo = lo };
}

inline fn sinhCoshDD(x: f64) struct { s: DD, c: DD } {
    // x >= 0
    // sinh(x) = e^(x-ln2) - e^(-x+ln2); cosh = sum
    const v1d = ddSub(dd(x), DD{ .hi = LN2_HI, .lo = LN2_LO });
    const a = expDDNormal(v1d);
    const v2d = ddSub(dd(-x), DD{ .hi = LN2_HI, .lo = LN2_LO });
    const v2f = ddToF64(v2d);
    var b: DD = .{ .hi = 0.0, .lo = 0.0 };
    if (v2f > -745.0) b = expDDNormal(v2d);
    const s = ddSub(a, b);
    const c = ddAdd(a, b);
    return .{ .s = s, .c = c };
}

pub fn sinhF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return a; // +-inf
    if (ab == 0) return a; // +-0 preserved
    const x = fromBits(a);
    const neg = signOfBits(a);
    const ax = absF(x);
    if (ax > 710.48) return if (neg) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    if (ax < 0.5) {
        // DD Taylor: x + x^3/3! + x^5/5! + ...
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        var term = xd;
        var sum = xd;
        var n: u32 = 3;
        while (n <= 25) : (n += 2) {
            term = ddDivF(ddMul(term, x2), @as(f64, @floatFromInt((n - 1) * n)));
            sum = ddAdd(sum, term);
        }
        var out = toBits(ddToF64(sum));
        if (neg) out |= SIGN_BIT;
        return canonFromBits(out);
    }
    const sc = sinhCoshDD(ax);
    var out = canonValue(ddToF64(sc.s));
    // Near the overflow threshold the internal DD sum can collapse to NaN
    // (inf - inf); the mathematical result there is simply +inf.
    if ((out & 0x7FFF_FFFF_FFFF_FFFF) > EXP_MASK) out = 0x7FF0_0000_0000_0000;
    if (neg) out |= SIGN_BIT;
    return out;
}

pub fn coshF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000;
    const ax = absF(fromBits(a));
    if (ax > 710.48) return 0x7FF0_0000_0000_0000;
    if (ax < 0.5) {
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        var term = dd(1.0);
        var sum = dd(1.0);
        var n: u32 = 2;
        while (n <= 26) : (n += 2) {
            term = ddDivF(ddMul(term, x2), @as(f64, @floatFromInt((n - 1) * n)));
            sum = ddAdd(sum, term);
        }
        return canonValue(ddToF64(sum));
    }
    const sc = sinhCoshDD(ax);
    var out = canonValue(ddToF64(sc.c));
    if ((out & 0x7FFF_FFFF_FFFF_FFFF) > EXP_MASK) out = 0x7FF0_0000_0000_0000;
    return out;
}

pub fn tanhF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) {
        if (signOfBits(a)) return 0xBFF0_0000_0000_0000;
        return 0x3FF0_0000_0000_0000;
    }
    if (ab == 0) return a; // +-0 preserved
    const neg = signOfBits(a);
    const ax = absF(fromBits(a));
    if (ax > 20.0) {
        return if (neg) 0xBFF0_0000_0000_0000 else 0x3FF0_0000_0000_0000;
    }
    var out: u64 = undefined;
    if (ax < 0.5) {
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        // sinh = x + x^3/3! + x^5/5! ... ; cosh = 1 + x^2/2! + x^4/4! ...
        var ts = xd;
        var ss = xd;
        var n: u32 = 3;
        while (n <= 25) : (n += 2) {
            ts = ddDivF(ddMul(ts, x2), @as(f64, @floatFromInt((n - 1) * n)));
            ss = ddAdd(ss, ts);
        }
        var tc = dd(1.0);
        var sc = dd(1.0);
        var m: u32 = 2;
        while (m <= 26) : (m += 2) {
            tc = ddDivF(ddMul(tc, x2), @as(f64, @floatFromInt((m - 1) * m)));
            sc = ddAdd(sc, tc);
        }
        out = canonValue(ddToF64(ddDiv(ss, sc)));
    } else {
        // tanh(x) = (1 - e^-2x) / (1 + e^-2x)
        const v = -2.0 * ax;
        if (v < -745.0) {
            out = 0x3FF0_0000_0000_0000;
        } else {
            const ud = expDDNormal(dd(v));
            const num = ddSub(dd(1.0), ud);
            const den = ddAdd(dd(1.0), ud);
            out = canonValue(ddToF64(ddDiv(num, den)));
        }
    }
    if (neg) out |= SIGN_BIT;
    return out;
}
