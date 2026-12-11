import { Secp256k1 } from 'ox'
import { KeyAuthorization, SignatureEnvelope, SignaturePreAuthorized } from 'ox/tempo'

globalThis.preAuthorizedProof = (accessKey, keychainSignature) => {
  const authorization = KeyAuthorization.from({
    address: accessKey,
    chainId: 42431n,
    type: 'secp256k1',
  })
  const signature = Secp256k1.sign({
    payload: KeyAuthorization.getSignPayload(authorization),
    privateKey: '0x' + '11'.repeat(32),
  })
  const keyAuthorization = KeyAuthorization.from(authorization, { signature })
  const wrapped = SignaturePreAuthorized.wrap({
    signature: SignatureEnvelope.from(keychainSignature),
    keyAuthorization,
  })
  return [wrapped, KeyAuthorization.serialize(keyAuthorization)]
}
