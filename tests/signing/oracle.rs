// Offline regression oracle. This binary never ships with Soko.
use soko_s3_core::{sigv4::{PayloadHashMode, sign_request}, types::*};
use std::io::{self, BufRead};

fn main() {
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let fields: Vec<_> = line.split('\t').collect();
        let [method, uri, region, time, token, hash] = fields[..] else {panic!("expected six fields")};
        let creds = Credentials {
            access_key_id: "EXAMPLE".into(),
            secret_access_key: "fixture-only".into(),
            session_token: (!token.is_empty()).then(|| token.to_owned()),
        };
        let mut head = HttpRequestHead {
            method: method.parse().unwrap(),
            uri: uri.into(),
            headers: vec![("Host".into(), "objects.example.test:9443".into()),
                          ("x-amz-meta-label".into(), "  a   b  ".into())],
        };
        sign_request(&mut head, &creds, region, &PayloadHashMode::ExactSha256(hash.into()),
                     Timestamp(time.parse().unwrap())).unwrap();
        println!("{}", head.headers.iter().find(|(k,_)| k=="authorization").unwrap().1);
    }
}
