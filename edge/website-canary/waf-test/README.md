# Website canary WAF replay

Run from the repository root with Python 3.10 or later, the Docker Compose plugin, and the WAF image already pulled at the digest in [compose.yml](../compose.yml). Set the session label to your registered Hub or native session ID.

```sh
docker compose -f edge/website-canary/compose.yml pull waf
python3 -B edge/website-canary/waf-test/replay.py --session wafq67
```

The runner reads the WAF image and environment from Compose. It mounts [baseline.conf](baseline.conf) or [waf.conf](../waf.conf) at the canary's exclusion path. Each run uses a labeled container with networking disabled and a loopback Nginx backend that returns 204. Synthetic requests go through the image's regular ModSecurity configuration. The runner temporarily enables synthetic-only auditing in the disposable container, prints statuses and rule IDs, and removes the containers and their logs. Use `--mode tuned` to run just the regression suite.

## Results

| Legitimate request within the WAF size limit | Baseline | Tuned | Baseline CRS match |
| --- | ---: | ---: | --- |
| Anonymous and signed-in page, GitHub callback, account login, event registration | 5 passed | 5 passed | |
| Plain homework autosave | 204 | 204 | |
| SQL homework autosave | 403 | 204 | 942100 |
| HTML homework autosave | 403 | 204 | 941100, 941160 |
| Studio multipart PNG and timezone JSON | 2 passed | 2 passed | |
| Plain project facets JSON | 204 | 204 | |
| Project evidence JSON with an HTML excerpt | 403 | 204 | 941100, 941160 |
| Project brief JSON with an HTML excerpt | 403 | 204 | 941100, 941160 |
| Project facet import over 8 KiB | 204 | 204 | |

The in-limit synthetic false-positive count fell from **4/14 to 0/14**. The homework exemption applies to the URL-encoded POST body field `answer` on the draft autosave route. The project exemptions apply to the JSON PUT body fields `brief` and `evidence.domain` on the single-project facets route. Each exemption applies only to its matched rules. The same harmless content still triggered inspection in other fields, paths, methods, body parsers and query arguments. The SQL rule still applied to the JSON brief.

Both configurations rejected the fixture marker, missing User-Agent, unsupported method and unsupported media type. A synthetic facet import over 128 KiB returned 400 with rule 200002 in both runs. That fixture fits the Django API's published 8 MiB request limit and illustrates a remaining size compatibility gap. The pinned image sets a 128 KiB body limit for non-file data, and the canary cache proxy separately caps the whole body at 1 MiB. The scope tests use synthetic requests and a fixed-return backend. Application authentication, write behavior and rate limiting require their own rehearsal.

## AWS scope comparison

The website CloudFront ACL in `aws-infra` `origin/main` at `98c3a8d73c5a255180e95dd18d0b3cb94a9a5eb0` allows by default. It runs Common at priority 0 and Known Bad Inputs at priority 1, followed by a 2,000-request per-IP limit over 300 seconds. The five Common overrides apply across the ACL and count `GenericRFI_BODY`, `EC2MetaDataSSRF_BODY`, `CrossSiteScripting_BODY`, `GenericLFI_BODY`, and `SizeRestrictions_BODY`. The AWS config retains BLOCK and COUNT records for 90 days. [Website ACL and logging](https://github.com/DataTalksClub/aws-infra/blob/98c3a8d73c5a255180e95dd18d0b3cb94a9a5eb0/main/edge-live/edge.tf#L509)

The canary retains CRS blocking at paranoia level 1 and inbound threshold 5. Its field-level target exclusions have narrower scope than the AWS body-rule count overrides. The engines use different signatures and body limits, and this replay records CRS decisions only. The deployed canary configuration keeps request auditing off.
