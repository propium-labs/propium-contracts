# Config in ~/.config/propium/contracts.env (600): POOL_MANAGER, USDC, WHYPE, OWNER, FEED_SIGNER, KEEPER, params.
# Deployer = Foundry keystore account `propium-deployer` (cast wallet import propium-deployer --interactive).
ENV ?= $(HOME)/.config/propium/contracts.env
RPC = $$(grep ^ELYSIUM_RPC_URL $(HOME)/.config/propium/alchemy.env | cut -d= -f2-)

test:
	forge test

wallet:
	cast wallet new
	@echo "Import it (paste the private key when asked, choose a password):"
	@echo "  cast wallet import propium-deployer --interactive"

plan:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) --account propium-deployer

deploy:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) --account propium-deployer --broadcast --verify --verifier sourcify

.PHONY: test wallet plan deploy

# ABI for front ends and the SDK: abi/PropiumVault.json (committed, refreshed on every contract change)
abi:
	forge build && mkdir -p abi && jq '.abi' out/PropiumVault.sol/PropiumVault.json > abi/PropiumVault.json

.PHONY: abi
