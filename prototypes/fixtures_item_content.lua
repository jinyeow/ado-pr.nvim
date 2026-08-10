-- PROTOTYPE FIXTURE — THROWAWAY.
--
-- Envelope shape taken from a real `items` response (prototypes/spike_read_path.lua's
-- `item-content-at-commit` probe, prototypes/spike_item-content-at-commit.json -- itself
-- gitignored and never committed, since it is a live capture against a real customer's
-- Azure DevOps org: real org name, real repository/blob GUIDs, real internal file
-- content). Every key below is preserved from that capture; every VALUE is invented
-- (fake org, fake GUIDs, fake path, fake content) so no customer data lives in this repo.
--
-- Same pattern as prototypes/fixtures_threads.lua: structure from a real response,
-- content invented.

return {
  _links = {
    blob = {
      href = 'https://dev.azure.com/Contoso/00000000-0000-0000-0000-000000000001/_apis/git/repositories/00000000-0000-0000-0000-000000000002/blobs/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    },
    repository = {
      href = 'https://dev.azure.com/Contoso/00000000-0000-0000-0000-000000000001/_apis/git/repositories/00000000-0000-0000-0000-000000000002',
    },
    self = {
      href = 'https://dev.azure.com/Contoso/00000000-0000-0000-0000-000000000001/_apis/git/repositories/00000000-0000-0000-0000-000000000002/items?path=%2Ffoo%2Fbar.txt&versionType=Commit&version=deadbeef00000000000000000000000000000000&versionOptions=None',
    },
  },
  commitId = 'deadbeef00000000000000000000000000000000',
  content = 'hello world\n',
  continuation_token = nil,
  gitObjectType = 'blob',
  objectId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  path = '/foo/bar.txt',
  url = 'https://dev.azure.com/Contoso/00000000-0000-0000-0000-000000000001/_apis/git/repositories/00000000-0000-0000-0000-000000000002/items?path=%2Ffoo%2Fbar.txt&versionType=Commit&version=deadbeef00000000000000000000000000000000&versionOptions=None',
}
