// Same second block as the watch's C encoder, byte for byte, and same decoded samples.
let input = (0..<64).map { Int16(($0 * 7919) % 20011 - 10005) }
var codec = ADPCM()
_ = codec.encode(input[...])
let block = codec.encode(input[...])
let bytes: [UInt8] = [38,35,74,31,177,34,44,43,211,194,34,44,43,194,194,34,44,43,194,194,34,44,44,194,178,50,45,194,194,34,44,43,194,194,34]
let samples: [Int16] = [-7182,-245,6061,-7316,1370,9266,-3656,5030,-6024,1154,10290,-2762,5924,-8290,1265,9951,-4263,5292,-6868,1028,8206,-3541,4355,-8567,119,8015,-4907,3779,-7275,-97,6429,-4250,2928,-8819,-923,6255,-5492,2404,-10518,-1832,6064,-6858,1828,-9226,-2048,7088,-5964,2722,10618,-2304,6382,-7832,1723,10409,-3805,5750,-6410,1486,8664,-3083,4813,-8109,577,8473]
precondition([UInt8](block) == bytes, "encoder differs from the watch")
precondition(ADPCM.decode(block) == samples, "decoder differs from the watch")
print("codec matches the watch")
