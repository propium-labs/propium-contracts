# Config in ~/.config/propium/contracts.env (600): POOL_MANAGER, USDC, WHYPE, OWNER, FEED_SIGNER, KEEPER, params.
# Deployer = Foundry keystore account `propium-deployer`; its password is in PASS (600, never printed).
ENV ?= $(HOME)/.config/propium/contracts.env
PASS ?= $(HOME)/.config/propium/deployer.pass
RPC = $$(grep ^ELYSIUM_RPC_URL $(HOME)/.config/propium/alchemy.env | cut -d= -f2-)
ACCOUNT = --account propium-deployer --password-file $(PASS)
DEPLOYER = $$(cast wallet address $(ACCOUNT))

test:
	forge test

wallet:
	cast wallet new
	@echo "Import it (paste the private key when asked, choose a password):"
	@echo "  cast wallet import propium-deployer --interactive"

address:
	@cast wallet address $(ACCOUNT)

balance:
	@cast balance --ether --rpc-url $(RPC) $(DEPLOYER)

plan:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) $(ACCOUNT) --sender $(DEPLOYER)

deploy:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) $(ACCOUNT) --sender $(DEPLOYER) --broadcast --verify --verifier sourcify

.PHONY: test wallet address balance plan deploy

# ABIs for front ends and the SDK: abi/*.json (committed, refreshed on every contract change)
abi:
	forge build && mkdir -p abi && jq '.abi' out/PropiumVault.sol/PropiumVault.json > abi/PropiumVault.json && jq '.abi' out/PropiumRouter.sol/PropiumRouter.json > abi/PropiumRouter.json

.PHONY: abi

# Tests against the deployed vault and router on a local Elysium mainnet fork, priced by the live signed feed.
# Nothing is broadcast. Set ELYSIUM_RPC_URL for your own RPC (default: the public Elysium RPC). Extra flags: ARGS=-vv
VAULT = 0x21A1D8904b760c49812C6fB6bf7a8d3941f66888
fork-test:
	@FEED_HOOKDATA=$$(curl -fsS "https://dapp.propium.app/api/feed?vault=$(VAULT)" | jq -r .hookData) forge test --match-path test/fork/LiveVault.t.sol $(ARGS)

.PHONY: fork-test
