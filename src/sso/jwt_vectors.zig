//! Fixed keys and tokens for the JWT tests and fuzz target. A throwaway RSA-2048 key
//! made for these tests signed them; only its public half is kept, so no new token can be
//! signed with it.

/// The time the tokens were made for, in Unix seconds.
pub const now: i64 = 1_765_000_000;

/// The client ID in their audience.
pub const client_id = "0123456789abcdef0123456789abcdef";

/// The key ID in their headers.
pub const key_id = "JWT-Signature-Key";

/// The public exponent, 65537, as a JWK's `e`.
pub const exponent = "AQAB";

/// The test key's RSA-2048 modulus, as a JWK's `n`.
pub const modulus =
    "1rFOLeXvFyVIMqGXd3uhgAxBVlv90VATT_CG2cVzKW2cI6ZZ7OWG7hWyFr_3uvuO469MkkqF52RO3Dre" ++
    "8ZH4q-mefhT9yQ8aq81wwSZPCYDi93GcY2O_IFJoQNXBIlt3d0j5_m8zbEBtTuCcNqJh97iJ13GJDBCd" ++
    "KK7aTJTWnJ4_8lLozOpmPt-pL19L0idVjotW_9H04i0PFxEPxF7GM1mojZA_7_TLDNVYj83G_pRDEUaj" ++
    "VM01eE07vjP2N_PTg4ypGZGOHcbuW99_rHFI0ZRBz8xy8jhsub02x7zc2G8p5q0JPQajNoGnq25OHwId" ++
    "Ic238O6-6_EwQBAAu6ldgQ";

/// A second key's modulus: `other_key` is signed by its key.
pub const modulus_other =
    "tiAwUAnUapbfh_EZeIzyxwg2f-yICoVtUA5jigr4dpSMFtXTxRjVsuWZuRhqKytjvREa4QCYCGGqeOHD" ++
    "Mozikgu33cuk94OVqg9PfgF6e-n8Pqst5vCdUbs7mOwPKl8Z9wNDv-qobCVLYHhxtvap8mtfrEmqaQLv" ++
    "S5Y4EMkY5b4D_tKm62POtK2tB8oGV1jYREZQ3-1dojphzvx8l0blbD-RlJXLHRUSUeo4PlbMdvRrZxD-" ++
    "05xHVCkGWhrz67M-w9cDn3P_S873NE89sRHBEvhm41aitzU6veUlPeziGGOwFYliWgAGZyMswqN-oNti" ++
    "I6BoAyCyf2ECSKIgfQx6Uw";

/// A token shaped like EVE's: every claim EVE sends, signed by `modulus`'s key, expiring at `now + 1200`.
pub const valid =
    "eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5IiwidHlwIjoiSldUIn0.eyJzY3Ai" ++
    "OlsicHVibGljRGF0YSIsImVzaS1za2lsbHMucmVhZF9za2lsbHMudjEiXSwianRpIjoiYjFmNmNiZDQt" ++
    "MWMyZi00ZjVmLTlhNDMtM2UyYjhmM2EwYzExIiwia2lkIjoiSldULVNpZ25hdHVyZS1LZXkiLCJzdWIi" ++
    "OiJDSEFSQUNURVI6RVZFOjIxMTI2MjU0MjgiLCJhenAiOiIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4" ++
    "OWFiY2RlZiIsInRlbmFudCI6InRyYW5xdWlsaXR5IiwidGllciI6ImxpdmUiLCJyZWdpb24iOiJ3b3Js" ++
    "ZCIsImF1ZCI6WyIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4OWFiY2RlZiIsIkVWRSBPbmxpbmUiXSwi" ++
    "bmFtZSI6Ikdld250aGFyIFRlc3QiLCJvd25lciI6IjhQbXpDZVRLYjRWRlVEckhMYy9BZVpYRFNXTT0i" ++
    "LCJleHAiOjE3NjUwMDEyMDAsImlhdCI6MTc2NTAwMDAwMCwiaXNzIjoiaHR0cHM6Ly9sb2dpbi5ldmVv" ++
    "bmxpbmUuY29tIn0.vsqPpOlatoqZA7ZHztUrfgQ1rAnYz42cX-9db51M8habltLxIap1FHoplmVpqNLR" ++
    "kQhXrhG2t43Ef1jvW8K_4U240uWI5RnCNrP9X_iWQgE6UBlzri7rGUwf15ydxZ8pBpKVxYWwRXl8gU2e" ++
    "Pw4rwCsOTr8sFoXVC8XR8Hb5k7Yz9IkjG_JjvA7u9_zG0TcqKHeJ8ztCuOvG5IhUzGyx7gh08aQ6Mjwe" ++
    "CP5zE2oVTvYTVPh8juLjNQBhMSBW1CYAHExOUFOfzgsl1rV54laRVKyI2yY6kGToe5QyR9DFqtd2cP5E" ++
    "mTCE6xHoV606z5LCe4hfkTdXV_Hk6hDnIVlJaQ";

/// Spacing, escapes, a nested unknown claim, `iss` without the scheme and `aud` in the other order, expiring at `now + 60`.
pub const escaped =
    "eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5IiwidHlwIjoiSldUIn0.eyAiaXNz" ++
    "IiA6ICJsb2dpbi5ldmVvbmxpbmUuY29tIiwgImF1ZCI6WyJFVkUgT25saW5lIiwgIjAxMjM0NTY3ODlh" ++
    "YmNkZWYwMTIzNDU2Nzg5YWJjZGVmIl0sICJleHRyYSI6IHsiYSI6IFsxLCB7ImIiOiBudWxsfSwgLTIu" ++
    "NWUzLCB0cnVlXX0sICJzdWIiOiJDSEFSQUNURVI6RVZFOjkwMDAwMDAxIiwgIm5hbWUiOiJPXHUwMDI3" ++
    "TmVpbC1TbWl0aCBcdTAwNDFcL2IiLCAib3duZXIiOiJhYlwvY2Q9IiwgImV4cCI6IDE3NjUwMDAwNjAg" ++
    "fQ.v_QFO0Pj-62hDtBFF_yH3H2ZYbeIT1yKnd76FvMHaJRVV5cjP9iJEauC0d4fb4txlFM_3drrJAvOG" ++
    "vPHOJRr9y7ahpqBjXDJBeyea1sspCbi9MZr96iy14d1WoyaO-WjdYK4yK94pNZ-3NuSHt6nS8WE-uBRL" ++
    "YM_qRXFHZfRruIDkz8P8rlDgA96lh1eqA-HMvbMH3eAoA4l_nDy-zf6CRT9kpO_cKPgSrh31EHEqevC9" ++
    "3ppp-jOk7wUzaC2vRU7RgwTtNTLIr-Bhpvkk4DcnKI856g-1vrbj0sByAAFWrUCF1rfxSB5opjqtCbbl" ++
    "HaIUp-MkpvYjx_ac70gI6cjMA";

/// `valid`'s claims under a header naming RS512.
pub const alg_rs512 =
    "eyJhbGciOiJSUzUxMiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5IiwidHlwIjoiSldUIn0.eyJzY3Ai" ++
    "OlsicHVibGljRGF0YSIsImVzaS1za2lsbHMucmVhZF9za2lsbHMudjEiXSwianRpIjoiYjFmNmNiZDQt" ++
    "MWMyZi00ZjVmLTlhNDMtM2UyYjhmM2EwYzExIiwia2lkIjoiSldULVNpZ25hdHVyZS1LZXkiLCJzdWIi" ++
    "OiJDSEFSQUNURVI6RVZFOjIxMTI2MjU0MjgiLCJhenAiOiIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4" ++
    "OWFiY2RlZiIsInRlbmFudCI6InRyYW5xdWlsaXR5IiwidGllciI6ImxpdmUiLCJyZWdpb24iOiJ3b3Js" ++
    "ZCIsImF1ZCI6WyIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4OWFiY2RlZiIsIkVWRSBPbmxpbmUiXSwi" ++
    "bmFtZSI6Ikdld250aGFyIFRlc3QiLCJvd25lciI6IjhQbXpDZVRLYjRWRlVEckhMYy9BZVpYRFNXTT0i" ++
    "LCJleHAiOjE3NjUwMDEyMDAsImlhdCI6MTc2NTAwMDAwMCwiaXNzIjoiaHR0cHM6Ly9sb2dpbi5ldmVv" ++
    "bmxpbmUuY29tIn0.UJPf_JlZiGp3geoFfknAC1uEboab7mF-KVrLE3LRG-B3CK5mV3hGLDWGD3V0jBWt" ++
    "M-mYb2259B8zN_f8xaUhafvV4pW-Cufhb8diFFvvRX5m7phzUxWgsGjfxVOgWez8b-i6x2Wumc9tASAy" ++
    "S0_4arn3VAbmjHTq9o55KoLRq8B-RD9Xh-B9XpxOKvhSjdNjlbnRlXk6NHXAH7qHUCStnckejqci18a5" ++
    "BxB5id9yK-cELqq2DC7mZBQTHtQ1mkV2bdrIqedgIGYNgUSOOxoTPUywjhAK-uFl1r7M8CBRAMOtkCz1" ++
    "scswLqQZoaQ2JtEXpBRy9TrGZPTatyU8aWS4pA";

/// `valid`'s claims under a header naming another key ID.
pub const kid_other =
    "eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5LTIiLCJ0eXAiOiJKV1QifQ.eyJzY" ++
    "3AiOlsicHVibGljRGF0YSIsImVzaS1za2lsbHMucmVhZF9za2lsbHMudjEiXSwianRpIjoiYjFmNmNiZ" ++
    "DQtMWMyZi00ZjVmLTlhNDMtM2UyYjhmM2EwYzExIiwia2lkIjoiSldULVNpZ25hdHVyZS1LZXkiLCJzd" ++
    "WIiOiJDSEFSQUNURVI6RVZFOjIxMTI2MjU0MjgiLCJhenAiOiIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1N" ++
    "jc4OWFiY2RlZiIsInRlbmFudCI6InRyYW5xdWlsaXR5IiwidGllciI6ImxpdmUiLCJyZWdpb24iOiJ3b" ++
    "3JsZCIsImF1ZCI6WyIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4OWFiY2RlZiIsIkVWRSBPbmxpbmUiX" ++
    "SwibmFtZSI6Ikdld250aGFyIFRlc3QiLCJvd25lciI6IjhQbXpDZVRLYjRWRlVEckhMYy9BZVpYRFNXT" ++
    "T0iLCJleHAiOjE3NjUwMDEyMDAsImlhdCI6MTc2NTAwMDAwMCwiaXNzIjoiaHR0cHM6Ly9sb2dpbi5ld" ++
    "mVvbmxpbmUuY29tIn0.vXGrgvS8nZQyABRNyGNKwRWAOyamrftRKzH7goGeP8dHMP41IuaN6np992Elx" ++
    "3T50Aa5oPDOImxb9388ufTM96jBjOy0UBNo0LmrSkmvCdwietGS33PH-dQ0IXytLde42U5XtuxIpP2ic" ++
    "0QSwxJ5yxxEb8Yi75ZPI7HCDWOu7dwvIiRVw96x3UgNgW9nOn3_1vb7dy2MFBDg5WCBAl5sm3epbstMr" ++
    "qV27nIOkq0uYWwv4TZpzWI2w9Zrf2rXBEwwfxjtZ-kDlt7PRrCx2XZUF1xkEFkoVjbsMT_MLxAMI9Egc" ++
    "fepUAEmPojDMqVLvyJAwOaFjrF4eOi1dEq0yTSuIw";

/// `valid`'s header and claims, signed by `modulus_other`'s key.
pub const other_key =
    "eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5IiwidHlwIjoiSldUIn0.eyJzY3Ai" ++
    "OlsicHVibGljRGF0YSIsImVzaS1za2lsbHMucmVhZF9za2lsbHMudjEiXSwianRpIjoiYjFmNmNiZDQt" ++
    "MWMyZi00ZjVmLTlhNDMtM2UyYjhmM2EwYzExIiwia2lkIjoiSldULVNpZ25hdHVyZS1LZXkiLCJzdWIi" ++
    "OiJDSEFSQUNURVI6RVZFOjIxMTI2MjU0MjgiLCJhenAiOiIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4" ++
    "OWFiY2RlZiIsInRlbmFudCI6InRyYW5xdWlsaXR5IiwidGllciI6ImxpdmUiLCJyZWdpb24iOiJ3b3Js" ++
    "ZCIsImF1ZCI6WyIwMTIzNDU2Nzg5YWJjZGVmMDEyMzQ1Njc4OWFiY2RlZiIsIkVWRSBPbmxpbmUiXSwi" ++
    "bmFtZSI6Ikdld250aGFyIFRlc3QiLCJvd25lciI6IjhQbXpDZVRLYjRWRlVEckhMYy9BZVpYRFNXTT0i" ++
    "LCJleHAiOjE3NjUwMDEyMDAsImlhdCI6MTc2NTAwMDAwMCwiaXNzIjoiaHR0cHM6Ly9sb2dpbi5ldmVv" ++
    "bmxpbmUuY29tIn0.QB1bFpSZ9k9o-siuArsbsvmQh1ptZAi1itxrAcIlG_rzvHqpGScSUy4eegPdrxpG" ++
    "otGBuoMdmwNXTxpeNK1qkvzJUGhTrddEHxmni7HJyvn8MDU4yFRWZF6aoo-QVWj9QC16eGGjT1u4BYkz" ++
    "CrPcVT1FaffRYZP_hwngwHEvKufOmlD7spS5x4rGVY0_ZgV-8mIV8ELpUJXlx26AHwc2itiZeSrAiNYm" ++
    "3U9cXeUdGEroYXFVCBji5mxCc8alDWeN4V1N-eYEbV7WnvAQaSWXw-iZT-iygiptFGeJIT5RZjI729t2" ++
    "FFrvnBnfclR4JCPxlDIMleAsCb3J3wk9YDMiKw";
