import { ethers } from "hardhat";

async function main() {
  const [deployer] = await ethers.getSigners();

  console.log("Deploying contracts with account:", deployer.address);

  const balance = await deployer.getBalance();
  console.log("Account balance:", balance.toString());

  const CryptoGold = await ethers.getContractFactory("CryptoGold");

  // Replace with your actual constructor arguments
  const cryptoGold = await CryptoGold.deploy(
    deployer.address,
    deployer.address
  );

  await cryptoGold.deployed();

  console.log("CryptoGold deployed to:", cryptoGold.address);
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
